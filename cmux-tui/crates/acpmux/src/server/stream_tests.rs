//! The socket reader's bounds and the writer's end (`stream.rs`, manaflow-ai/cmuxterm-hq#2888).

use super::{Limits, Taken, read_lines, v2_upgrade, write_lines};
use acpmux_book::index::SummaryIndex;
use acpmux_client::{Change, Client};
use acpmux_core::life::V2;
use serde_json::json;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot};

const MAX: usize = 1024;
const LIMITS: Limits = Limits { line: MAX, small: 64 };
const WAIT: Duration = Duration::from_secs(10);
/// No v2 test asks for a pipe.
static NOT_PIPED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The client's end, what the server reads, the line that ends the connection, and the reader.
fn reader(
    lines: usize,
) -> (
    tokio::io::DuplexStream,
    mpsc::Receiver<String>,
    oneshot::Receiver<String>,
    tokio::task::JoinHandle<()>,
) {
    let (client, server) = tokio::io::duplex(4 * MAX);
    let (in_tx, in_rx) = mpsc::channel(lines);
    let (last_tx, last_rx) = oneshot::channel();
    let task = tokio::spawn(async move {
        read_lines(server, in_tx, last_tx, LIMITS, None, &NOT_PIPED).await;
    });
    (client, in_rx, last_rx, task)
}

fn too_large(line: &str) {
    let reply: serde_json::Value = serde_json::from_str(line).unwrap();
    assert!(reply["id"].is_null(), "{reply}");
    assert_eq!(reply["error"]["data"]["reason"], "message.too_large", "{reply}");
    assert_eq!(reply["error"]["data"]["limit"], MAX, "{reply}");
}

#[tokio::test]
async fn lines_up_to_the_limit_go_through_whole() {
    let (mut client, mut in_rx, _last, task) = reader(256);
    let at_limit = "x".repeat(MAX);
    // At the limit with a `\r\n` too: the `\r` is not part of the line.
    client.write_all(format!("{{}}\r\n{at_limit}\n{at_limit}\r\nlast").as_bytes()).await.unwrap();
    drop(client);
    assert_eq!(in_rx.recv().await.as_deref(), Some("{}"));
    assert_eq!(in_rx.recv().await.as_deref(), Some(at_limit.as_str()));
    assert_eq!(in_rx.recv().await.as_deref(), Some(at_limit.as_str()));
    assert_eq!(in_rx.recv().await.as_deref(), Some("last"));
    assert_eq!(in_rx.recv().await, None);
    task.await.unwrap();
}

#[tokio::test]
async fn a_longer_line_ends_the_connection_with_an_error_saying_why() {
    let (mut client, mut in_rx, last, task) = reader(256);
    let over = "x".repeat(MAX + 1);
    client.write_all(format!("{{}}\n{over}\n{{}}\n").as_bytes()).await.unwrap();
    assert_eq!(in_rx.recv().await.as_deref(), Some("{}"));
    // Nothing after it is read: the line itself, nor the request behind it.
    assert_eq!(in_rx.recv().await, None);
    task.await.unwrap();
    too_large(&last.await.expect("an error before the connection ends"));
}

#[tokio::test]
async fn one_byte_past_the_limit_is_refused_with_or_without_a_carriage_return() {
    for end in ["\n", "\r\n"] {
        let (mut client, mut in_rx, last, task) = reader(256);
        client.write_all(format!("{}{end}", "x".repeat(MAX + 1)).as_bytes()).await.unwrap();
        assert_eq!(in_rx.recv().await, None, "{end:?}");
        task.await.unwrap();
        too_large(&last.await.unwrap());
    }
}

/// The reader stops at the limit: a client that never sends a newline cannot make it keep
/// reading (and holding) more.
#[tokio::test]
async fn a_line_with_no_end_is_not_read_past_the_limit() {
    let (mut client, mut in_rx, _last, task) = reader(256);
    let endless = vec![b'x'; 64 * MAX];
    let wrote = tokio::time::timeout(WAIT, client.write_all(&endless))
        .await
        .expect("the reader stopped reading without closing");
    assert!(wrote.is_err(), "the reader read all of it");
    assert_eq!(in_rx.recv().await, None);
    task.await.unwrap();
}

/// A large line waits for the lines before it to be taken, so the server's inbound queue holds
/// one large line at most, not one per slot.
#[tokio::test]
async fn a_large_line_waits_until_the_lines_before_it_are_taken() {
    let (mut client, mut in_rx, _last, _task) = reader(4);
    let large = "y".repeat(LIMITS.small + 1);
    client.write_all(format!("a\nb\n{large}\n").as_bytes()).await.unwrap();
    // The small ones are in; the large one is not, while they wait.
    tokio::time::timeout(WAIT, async {
        while in_rx.len() < 2 {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    for _ in 0..100 {
        tokio::task::yield_now().await;
    }
    assert_eq!(in_rx.len(), 2);
    assert_eq!(in_rx.recv().await.as_deref(), Some("a"));
    assert_eq!(in_rx.len(), 1, "the large line went in before the lines before it were taken");
    assert_eq!(in_rx.recv().await.as_deref(), Some("b"));
    assert_eq!(in_rx.recv().await.as_deref(), Some(large.as_str()));
}

/// The writer's ends: what the client reads, the queue's sender (that request handlers hold),
/// the last line's sender, and the writer.
fn writer(
    buffer: usize,
) -> (
    tokio::io::DuplexStream,
    mpsc::Sender<String>,
    oneshot::Sender<String>,
    tokio::task::JoinHandle<()>,
) {
    let (client, server) = tokio::io::duplex(buffer);
    let (out_tx, out_rx) = mpsc::channel(16);
    let (last_tx, last_rx) = oneshot::channel();
    let task = tokio::spawn(async move {
        // These are v1 writer tests; returning the transport to a join handle
        // would retain the write half after the last line instead of closing it.
        drop(write_lines(server, out_rx, last_rx).await);
    });
    (client, out_tx, last_tx, task)
}

/// The last line goes out and the connection ends, though handlers still hold the queue.
#[tokio::test]
async fn the_last_line_ends_the_connection_while_handlers_hold_the_queue() {
    let (mut client, out_tx, last_tx, task) = writer(4 * MAX);
    out_tx.send("a\n".to_owned()).await.unwrap();
    let mut first = [0u8; 2];
    client.read_exact(&mut first).await.unwrap();
    assert_eq!(&first, b"a\n");
    last_tx.send("bye\n".to_owned()).unwrap();
    let mut rest = String::new();
    tokio::time::timeout(WAIT, client.read_to_string(&mut rest))
        .await
        .expect("the connection did not end")
        .unwrap();
    assert_eq!(rest, "bye\n");
    task.await.unwrap();
    drop(out_tx);
}

/// A line half written when the last one comes is finished first, so the client never reads a
/// cut line.
#[tokio::test]
async fn a_line_half_written_is_finished_before_the_last_one() {
    let (mut client, out_tx, last_tx, task) = writer(8);
    let long = format!("{}\n", "z".repeat(64));
    out_tx.send(long.clone()).await.unwrap();
    let mut some = [0u8; 8];
    client.read_exact(&mut some).await.unwrap();
    last_tx.send("bye\n".to_owned()).unwrap();
    let mut rest = String::new();
    tokio::time::timeout(WAIT, client.read_to_string(&mut rest)).await.unwrap().unwrap();
    assert_eq!(format!("{}{rest}", std::str::from_utf8(&some).unwrap()), format!("{long}bye\n"));
    task.await.unwrap();
    drop(out_tx);
}

/// A client that reads nothing still has its connection ended, within the wait.
#[tokio::test(start_paused = true)]
async fn a_client_that_reads_nothing_cannot_keep_the_connection_open() {
    let (_client, out_tx, last_tx, task) = writer(8);
    out_tx.send("x".repeat(MAX)).await.unwrap();
    tokio::task::yield_now().await;
    last_tx.send("bye\n".to_owned()).unwrap();
    tokio::time::timeout(WAIT, task).await.expect("the writer waited for the client").unwrap();
    drop(out_tx);
}

/// A reader that ends with no last line (the client closed its side) leaves the replies still
/// owed to go out.
#[tokio::test]
async fn replies_still_go_out_after_the_client_stops_sending() {
    let (mut client, out_tx, last_tx, task) = writer(4 * MAX);
    drop(last_tx);
    out_tx.send("reply\n".to_owned()).await.unwrap();
    drop(out_tx);
    let mut all = String::new();
    tokio::time::timeout(WAIT, client.read_to_string(&mut all)).await.unwrap().unwrap();
    assert_eq!(all, "reply\n");
    task.await.unwrap();
}

/// The Cloud carrier's header names a person on the carrier socket only (`carrier.rs`): an HTTP
/// upgrade that carries it on the daemon's own socket ends the connection, and nothing it sent
/// reaches the server, the JSON-RPC line after it included.
#[tokio::test]
async fn an_http_upgrade_with_the_carrier_header_ends_the_connection() {
    let (mut client, mut in_rx, last, task) = reader(256);
    let head = concat!(
        "GET / HTTP/1.1\r\n",
        "Host: carrier\r\n",
        "Upgrade: websocket\r\n",
        "Connection: Upgrade\r\n",
        "x-acpmux-carrier: {\"vmk\":\"owner\",\"sub\":\"u\",\"team\":\"t\"}\r\n",
        "\r\n",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n",
    );
    client.write_all(head.as_bytes()).await.unwrap();
    assert_eq!(in_rx.recv().await, None);
    task.await.unwrap();
    let reply: serde_json::Value =
        serde_json::from_str(&last.await.expect("an error before the connection ends")).unwrap();
    assert_eq!(reply["error"]["data"]["reason"], "carrier.wrong_socket", "{reply}");
    // A JSON-RPC first line is no HTTP request.
    for line in ["{\"jsonrpc\":\"2.0\"}", "GET", "get / HTTP/1.1", "GET / HTTP/1.1 x"] {
        assert!(!super::http_request_line(line), "{line}");
    }
    assert!(super::http_request_line("POST /x HTTP/1.0\r"));
}

#[test]
fn v2_upgrade_grants_the_named_surfaces_that_are_on() {
    let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
    let v2 = V2::with_surfaces(hub, writer, ["list".to_owned()].into_iter().collect());
    let granted =
        |surfaces| v2_upgrade(&upgrade_line(surfaces), &v2).map(|(_, granted, _)| granted);
    assert_eq!(granted(json!(["list"])), Some(vec!["list".to_owned()]));
    // `chat` is off: the upgrade is granted for `list` alone, not answered as v1.
    assert_eq!(granted(json!(["list", "chat"])), Some(vec!["list".to_owned()]));
    // A name this build does not know is passed over, never an error.
    assert_eq!(granted(json!(["act", "list"])), Some(vec!["list".to_owned()]));
    // Nothing granted: the v1 answer.
    assert_eq!(granted(json!(["chat"])), None);
    assert_eq!(granted(json!(["act"])), None);
}

#[test]
fn v2_upgrade_picks_the_newest_protocol_both_ranges_hold() {
    let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
    let v2 = V2::with_surfaces(hub, writer, ["list".to_owned()].into_iter().collect());
    let line =
        |params: serde_json::Value| crate::rpc::Message::request(1, "_acpmux/v2", params).to_line();
    let picked = |params| v2_upgrade(&line(params), &v2).map(|(_, _, protocol)| protocol);
    // A client from before ranges, and one that speaks only this build's protocol.
    assert_eq!(picked(json!({"protocol": 2, "surfaces": ["list"]})), Some(2));
    // A client a release ahead whose range still holds 2: it is served, at 2.
    assert_eq!(picked(json!({"protocol": 3, "minProtocol": 2, "surfaces": ["list"]})), Some(2));
    // Ranges that do not meet stay on v1.
    assert_eq!(picked(json!({"protocol": 3, "surfaces": ["list"]})), None);
    assert_eq!(picked(json!({"protocol": 1, "surfaces": ["list"]})), None);
    assert_eq!(picked(json!({"protocol": 70000, "minProtocol": 2, "surfaces": ["list"]})), None);
}

fn upgrade_line(surfaces: serde_json::Value) -> String {
    crate::rpc::Message::request(1, "_acpmux/v2", json!({"protocol": 2, "surfaces": surfaces}))
        .to_line()
}

#[test]
fn upgrade_rejects_malformed_or_non_stream_surfaces() {
    let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
    let v2 = V2::with_surfaces(hub, writer, ["list".into(), "books".into()].into_iter().collect());
    for surfaces in [json!([]), json!(["list", 2]), json!(["books"]), json!("list")] {
        assert!(v2_upgrade(&upgrade_line(surfaces), &v2).is_none());
    }
}

#[tokio::test]
async fn upgrade_is_only_the_first_line_and_preserves_v1_eof() {
    let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
    let v2 = V2::new(hub, writer);
    let (mut client, server) = tokio::io::duplex(4 * MAX);
    let (tx, mut rx) = mpsc::channel(16);
    let (last, _last_rx) = oneshot::channel();
    let upgrade = upgrade_line(json!(["list"]));
    client.write_all(format!("{{}}\n{upgrade}tail").as_bytes()).await.unwrap();
    client.shutdown().await.unwrap();
    tokio::time::timeout(WAIT, async {
        // The later upgrade exceeds `small`: the reader waits for the first
        // line to be consumed before admitting it, just as on a v1 connection.
        let (handoff, ()) =
            tokio::join!(read_lines(server, tx, last, LIMITS, Some(&v2), &NOT_PIPED), async {
                assert_eq!(rx.recv().await.as_deref(), Some("{}"));
                assert_eq!(rx.recv().await.as_deref(), Some(upgrade.trim_end()));
                assert_eq!(rx.recv().await.as_deref(), Some("tail"));
                assert!(rx.recv().await.is_none());
            });
        assert!(handoff.is_none());
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn enabled_upgrade_keeps_http_and_oversize_first_line_errors() {
    for (line, reason) in [
        ("GET / HTTP/1.1\r\n".into(), "carrier.wrong_socket"),
        (format!("{}\n", "x".repeat(MAX + 1)), "message.too_large"),
    ] {
        let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
        let v2 = V2::new(hub, writer);
        let (mut client, server) = tokio::io::duplex(4 * MAX);
        let (tx, mut rx) = mpsc::channel(16);
        let (last, last_rx) = oneshot::channel();
        client.write_all(line.as_bytes()).await.unwrap();
        assert!(read_lines(server, tx, last, LIMITS, Some(&v2), &NOT_PIPED).await.is_none());
        assert!(rx.recv().await.is_none());
        let reply: serde_json::Value = serde_json::from_str(&last_rx.await.unwrap()).unwrap();
        assert_eq!(
            reply.pointer("/error/data/reason").and_then(serde_json::Value::as_str),
            Some(reason)
        );
    }
}

async fn v2_frame(reader: &mut (impl tokio::io::AsyncRead + Unpin)) -> acpmux_core::wire::Frame {
    let mut header = [0; 4];
    reader.read_exact(&mut header).await.unwrap();
    let mut bytes = vec![0; u32::from_be_bytes(header) as usize];
    reader.read_exact(&mut bytes).await.unwrap();
    let mut encoded = header.to_vec();
    encoded.extend(bytes);
    acpmux_core::wire::Frame::from_encoded(&encoded).unwrap()
}

#[tokio::test]
async fn upgrade_read_ahead_reaches_hello_then_list_window() {
    use acpmux_core::wire::{Frame, FrameKind};
    tokio::time::timeout(WAIT, async {
        let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
        let v2 = V2::new(hub, writer);
        let v1 = memory_v1();
        let (mut client, server) = tokio::io::duplex(8192);
        let (rd, wr) = tokio::io::split(server);
        let (tx, _rx) = mpsc::channel(16);
        let (last, _last_rx) = oneshot::channel();
        let task = tokio::spawn(async move {
            let Some(Taken::V2(upgrade)) =
                read_lines(rd, tx, last, LIMITS, Some(&v2), &NOT_PIPED).await
            else {
                panic!("the first line did not upgrade")
            };
            upgrade.serve(wr, &v1, &v2, "test".into()).await.unwrap();
        });
        let hello = Frame::json(
            FrameKind::Request,
            &json!({
                "method":"hello", "params":{"clientKind":"test", "protocol":2}
            }),
        )
        .unwrap();
        let mut combined = upgrade_line(json!(["list"])).into_bytes();
        combined.extend(hello.encode());
        client.write_all(&combined).await.unwrap();
        let mut reply = Vec::new();
        loop {
            let byte = client.read_u8().await.unwrap();
            if byte == b'\n' {
                break;
            }
            reply.push(byte);
        }
        let reply: serde_json::Value = serde_json::from_slice(&reply).unwrap();
        assert_eq!(reply.pointer("/result/upgrade"), Some(&json!(true)));
        assert_eq!(v2_frame(&mut client).await.kind, FrameKind::Hello);
        let sub = Frame::json(
            FrameKind::Request,
            &json!({
                "method":"sub", "params":{"sid":"s", "stream":"list"}
            }),
        )
        .unwrap();
        client.write_all(&sub.encode()).await.unwrap();
        let window = v2_frame(&mut client).await;
        assert_eq!(window.kind, FrameKind::Window);
        assert_eq!(
            window.decode_json::<serde_json::Value>().unwrap().get("sid"),
            Some(&json!("s"))
        );
        drop(client);
        task.await.unwrap();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn an_upgrade_naming_a_surface_that_is_off_keeps_the_rest() {
    use acpmux_core::wire::{Frame, FrameKind};
    tokio::time::timeout(WAIT, async {
        let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
        let v2 = V2::with_surfaces(hub, writer, ["list".to_owned()].into_iter().collect());
        let v1 = memory_v1();
        let (mut client, server) = tokio::io::duplex(8192);
        let (rd, wr) = tokio::io::split(server);
        let (tx, _rx) = mpsc::channel(16);
        let (last, _last_rx) = oneshot::channel();
        let task = tokio::spawn(async move {
            let Some(Taken::V2(upgrade)) =
                read_lines(rd, tx, last, LIMITS, Some(&v2), &NOT_PIPED).await
            else {
                panic!("the first line did not upgrade")
            };
            upgrade.serve(wr, &v1, &v2, "test".into()).await.unwrap();
        });
        let request =
            |value: serde_json::Value| Frame::json(FrameKind::Request, &value).unwrap().encode();
        let mut combined = upgrade_line(json!(["list", "chat"])).into_bytes();
        combined.extend(request(json!({
            "method":"hello", "params":{"clientKind":"test", "protocol":2}
        })));
        client.write_all(&combined).await.unwrap();
        let mut reply = Vec::new();
        loop {
            let byte = client.read_u8().await.unwrap();
            if byte == b'\n' {
                break;
            }
            reply.push(byte);
        }
        let reply: serde_json::Value = serde_json::from_slice(&reply).unwrap();
        assert_eq!(reply.pointer("/result/upgrade"), Some(&json!(true)));
        assert_eq!(reply.pointer("/result/surfaces"), Some(&json!(["list"])));
        assert_eq!(v2_frame(&mut client).await.kind, FrameKind::Hello);
        // A chat `sub` on a connection not granted `chat` is answered `error`, and the
        // connection stays up for the list.
        client
            .write_all(&request(json!({
                "method":"sub", "params":{"sid":"c", "stream":"chat:c1", "anchor":"end"}
            })))
            .await
            .unwrap();
        let error = v2_frame(&mut client).await;
        assert_eq!(error.kind, FrameKind::Error);
        client
            .write_all(&request(json!({"method":"sub", "params":{"sid":"s", "stream":"list"}})))
            .await
            .unwrap();
        let window = v2_frame(&mut client).await;
        assert_eq!(window.kind, FrameKind::Window);
        drop(client);
        task.await.unwrap();
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn trigger_admission_cannot_be_followed_by_an_upgrade() {
    let (hub, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
    let v2 = V2::new(hub, writer);
    let (mut client, server) = tokio::io::duplex(4 * MAX);
    let (tx, mut rx) = mpsc::channel(16);
    let (last, _last_rx) = oneshot::channel();
    let trigger = crate::rpc::Message::request(1, "trigger/chat.ensure", json!({})).to_line();
    let upgrade = upgrade_line(json!(["list"]));
    client.write_all(format!("{trigger}{upgrade}").as_bytes()).await.unwrap();
    client.shutdown().await.unwrap();
    tokio::time::timeout(WAIT, async {
        let (handoff, ()) =
            tokio::join!(read_lines(server, tx, last, LIMITS, Some(&v2), &NOT_PIPED), async {
                assert_eq!(rx.recv().await.as_deref(), Some(trigger.trim_end()));
                assert_eq!(rx.recv().await.as_deref(), Some(upgrade.trim_end()));
                assert!(rx.recv().await.is_none());
            });
        assert!(handoff.is_none());
    })
    .await
    .unwrap();
}

#[test]
fn upgrade_canonicalizes_repeated_surfaces() {
    let (hub, writer) = acpmux_core::hub::Hub::new(acpmux_book::index::SummaryIndex::new());
    let v2 = V2::with_surfaces(hub, writer, ["list".into(), "chat".into()].into_iter().collect());
    let (_, surfaces, _) =
        v2_upgrade(&upgrade_line(json!(["chat", "list", "chat", "list"])), &v2).unwrap();
    assert_eq!(surfaces, ["list", "chat"]);
}

#[cfg(unix)]
#[tokio::test]
async fn hello_run_id_matches_status_on_a_second_connection() {
    use acpmux_core::wire::{Frame, FrameKind, HelloReply};
    use std::sync::Arc;
    use tokio::io::AsyncBufReadExt;
    tokio::time::timeout(WAIT, async {
        let mut config = crate::config::Config::default();
        config.store.mode = crate::config::StoreMode::Memory;
        let store =
            crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
        let hub = crate::hub::Hub::new(config, store);
        let (list, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
        let v2 = Arc::new(V2::new(list, writer));
        let (mut client, server) = tokio::net::UnixStream::pair().unwrap();
        let upgraded = tokio::spawn(super::serve_stream(
            hub.clone(),
            server,
            None,
            false,
            crate::sender_harness::SocketPeer::Unknown,
            Some(v2),
        ));
        let hello = Frame::json(
            FrameKind::Request,
            &json!({
                "method":"hello", "params":{"clientKind":"test", "protocol":2}
            }),
        )
        .unwrap();
        let mut combined = upgrade_line(json!(["list"])).into_bytes();
        combined.extend(hello.encode());
        client.write_all(&combined).await.unwrap();
        // Keep any read-ahead in this reader: it includes hello's framed reply.
        let mut client = tokio::io::BufReader::new(client);
        let mut line = String::new();
        client.read_line(&mut line).await.unwrap();
        let reply: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(reply.pointer("/result/upgrade"), Some(&json!(true)));
        let frame = v2_frame(&mut client).await;
        assert_eq!(frame.kind, FrameKind::Hello);
        let hello: HelloReply = frame.decode_json().unwrap();

        let (mut status_client, server) = tokio::net::UnixStream::pair().unwrap();
        let status_task = tokio::spawn(super::serve_stream(
            hub.clone(),
            server,
            None,
            false,
            crate::sender_harness::SocketPeer::Unknown,
            None,
        ));
        status_client
            .write_all(
                crate::rpc::Message::request(1, crate::rpc::method::MUX_STATUS, json!({}))
                    .to_line()
                    .as_bytes(),
            )
            .await
            .unwrap();
        let mut status_client = tokio::io::BufReader::new(status_client);
        let status = loop {
            line.clear();
            assert_ne!(status_client.read_line(&mut line).await.unwrap(), 0);
            let reply: serde_json::Value = serde_json::from_str(&line).unwrap();
            if reply.get("id") == Some(&json!(1)) {
                break reply;
            }
        };
        assert_eq!(status.pointer("/result/personInstance"), Some(&json!(hello.daemon_id)));
        assert_eq!(hello.daemon_id, hub.run_id());
        drop(client);
        drop(status_client);
        upgraded.await.unwrap();
        status_task.await.unwrap();
    })
    .await
    .unwrap();
}

/// A daemon's model catalog, new on each fetch.
#[cfg(unix)]
struct NewCatalogEachFetch(std::sync::atomic::AtomicU32);

#[cfg(unix)]
impl crate::catalog::fetch::Fetcher for NewCatalogEachFetch {
    fn fetch<'a>(
        &'a self,
        _: Option<&'a str>,
    ) -> futures::future::BoxFuture<'a, Result<crate::catalog::fetch::FetchOutcome, String>> {
        let n = self.0.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let body = json!({
            "schemaVersion": 1,
            "generatedAt": format!("2026-11-19T00:00:00.{:03}Z", n % 1000),
            "source": "snapshot",
            "harnesses": [
                {"id": "pi", "name": "Pi", "brand": "pi", "families": ["pi"], "modelSource": "probe", "models": []}
            ],
            "models": {},
            "providers": {}
        });
        Box::pin(async move {
            Ok(crate::catalog::fetch::FetchOutcome::Body {
                body: serde_json::to_vec(&body).unwrap(),
                etag: None,
            })
        })
    }
}

/// The catalog changes between a connection's accept and its first line (a daemon that just
/// started fetches it). Nothing is sent to it: that line may be an upgrade, a pipe or a phone's
/// lane, whose client reads the next line as its answer. A connection that asked anything hears it.
#[cfg(unix)]
#[tokio::test]
async fn a_catalog_change_is_not_sent_to_a_connection_that_asked_nothing() {
    use std::sync::Arc;
    use tokio::io::AsyncBufReadExt;
    tokio::time::timeout(WAIT, async {
        let mut config = crate::config::Config::default();
        config.store.mode = crate::config::StoreMode::Memory;
        let store =
            crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
        let hub = crate::hub::Hub::new(config, store);
        let dir = tempfile::tempdir().unwrap();
        hub.catalog.attach(
            dir.path().to_path_buf(),
            Some(Arc::new(NewCatalogEachFetch(Default::default()))),
        );
        let (list, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
        let v2 = Arc::new(V2::new(list, writer));
        let serve = || {
            let (client, server) = tokio::net::UnixStream::pair().unwrap();
            let peer = crate::sender_harness::SocketPeer::Unknown;
            let task =
                super::serve_stream(hub.clone(), server, None, false, peer, Some(v2.clone()));
            (client, tokio::spawn(task))
        };
        let (fresh, fresh_served) = serve();
        let (mut asked, asked_served) = serve();
        let status = crate::rpc::Message::request(1, crate::rpc::method::MUX_STATUS, json!({}));
        asked.write_all(status.to_line().as_bytes()).await.unwrap();
        let mut asked = tokio::io::BufReader::new(asked).lines();
        let mut heard = 0;
        while heard < 3 {
            let line = asked.next_line().await.unwrap().unwrap();
            let line: serde_json::Value = serde_json::from_str(&line).unwrap();
            heard += usize::from(line["method"] == crate::catalog::EVENT_CHANGED);
            hub.catalog.refresh(true).await;
        }
        let mut early = vec![0; 4096];
        match fresh.try_read(&mut early) {
            Ok(read) => early.truncate(read),
            Err(error) => {
                assert_eq!(error.kind(), std::io::ErrorKind::WouldBlock);
                early.clear();
            }
        }
        let early = String::from_utf8_lossy(&early);
        assert_eq!(early, "", "sent before the connection asked anything");
        let (reader, writer) = fresh.into_split();
        let opened = acpmux_client::tokio_list::open(reader, writer).await.unwrap();
        assert!(matches!(opened, acpmux_client::tokio_list::Opened::List(_)));
        drop((opened, asked));
        fresh_served.await.unwrap();
        asked_served.await.unwrap();
    })
    .await
    .unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn client_falls_back_when_v2_is_disabled_on_the_daemon() {
    use serde_json::Value;
    use tokio::io::AsyncBufReadExt;

    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(config, store);
    let (mut socket, server) = tokio::net::UnixStream::pair().unwrap();
    let task = tokio::spawn(super::serve_stream(
        hub,
        server,
        None,
        false,
        crate::sender_harness::SocketPeer::Unknown,
        None,
    ));

    let mut client = Client::<Value>::new(["list"]);
    client.connected();
    socket.write_all(&client.take_send().unwrap()).await.unwrap();
    let mut socket = tokio::io::BufReader::new(socket);
    let mut line = String::new();
    tokio::time::timeout(WAIT, socket.read_line(&mut line)).await.unwrap().unwrap();
    assert_eq!(client.received(line.as_bytes()), line.len());
    assert!(matches!(client.next_change(), Some(Change::Fallback(bytes)) if bytes.is_empty()));

    drop(socket);
    task.await.unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn client_rejects_a_daemon_result_that_is_not_an_upgrade() {
    use serde_json::Value;
    use tokio::io::AsyncBufReadExt;

    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = crate::hub::Hub::new(config, store);
    let (mut socket, server) = tokio::net::UnixStream::pair().unwrap();
    let task = tokio::spawn(super::serve_stream(
        hub,
        server,
        None,
        false,
        crate::sender_harness::SocketPeer::Unknown,
        None,
    ));

    let mut client = Client::<Value>::new(["list"]);
    client.connected();
    // Keep the daemon in its normal v1 path and ask for a valid response whose
    // result has no `upgrade` marker.
    socket
        .write_all(
            crate::rpc::Message::request(1, crate::rpc::method::MUX_STATUS, json!({}))
                .to_line()
                .as_bytes(),
        )
        .await
        .unwrap();
    let mut socket = tokio::io::BufReader::new(socket);
    let mut line = String::new();
    tokio::time::timeout(WAIT, socket.read_line(&mut line)).await.unwrap().unwrap();
    assert_eq!(client.received(line.as_bytes()), line.len());
    assert!(
        matches!(client.next_change(), Some(Change::Error { method, code, .. }) if method == "frame" && code == "invalid upgrade reply: a result without the upgrade")
    );

    drop(socket);
    task.await.unwrap();
}

/// A v1 hub over a store in memory: no chat has a directory, so none has a book.
fn memory_v1() -> std::sync::Arc<crate::hub::Hub> {
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    crate::hub::Hub::new(config, store)
}

/// Writes `request` as a v2 request frame.
async fn v2_send(writer: &mut (impl tokio::io::AsyncWrite + Unpin), request: serde_json::Value) {
    let frame =
        acpmux_core::wire::Frame::json(acpmux_core::wire::FrameKind::Request, &request).unwrap();
    writer.write_all(&frame.encode()).await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn an_upgraded_connection_granted_chat_gets_a_v1_chat_s_window_and_no_other() {
    use acpmux_core::wire::FrameKind;
    let id = crate::god_fixture::chat_id(0);
    let home = crate::hub::book_tee::tests::home(&[(id.clone(), 20, 64 << 10)], true).await;
    let registry = home.tee().registry().clone();
    let v1 = home.hub.clone();
    tokio::time::timeout(WAIT * 6, async move {
        let (list, writer) = acpmux_core::hub::Hub::new(SummaryIndex::new());
        let surfaces = ["list", "chat"].into_iter().map(str::to_owned).collect();
        let v2 = V2::with_surfaces(list, writer, surfaces).with_registry(registry);
        let (mut client, server) = tokio::io::duplex(1 << 20);
        let (rd, wr) = tokio::io::split(server);
        let (tx, _rx) = mpsc::channel(16);
        let (last, _last_rx) = oneshot::channel();
        let task = tokio::spawn(async move {
            let Some(Taken::V2(upgrade)) =
                read_lines(rd, tx, last, LIMITS, Some(&v2), &NOT_PIPED).await
            else {
                panic!("the first line did not upgrade")
            };
            upgrade.serve(wr, &v1, &v2, "test".into()).await.unwrap();
        });
        client.write_all(upgrade_line(json!(["list", "chat"])).as_bytes()).await.unwrap();
        let mut reply = Vec::new();
        loop {
            let byte = client.read_u8().await.unwrap();
            if byte == b'\n' {
                break;
            }
            reply.push(byte);
        }
        let reply: serde_json::Value = serde_json::from_slice(&reply).unwrap();
        assert_eq!(reply.pointer("/result/surfaces"), Some(&json!(["list", "chat"])));
        let hello = json!({"method":"hello", "params":{"clientKind":"test", "protocol":2}});
        v2_send(&mut client, hello).await;
        assert_eq!(v2_frame(&mut client).await.kind, FrameKind::Hello);
        v2_send(
            &mut client,
            json!({"method":"sub", "params":{"sid":"c", "stream": format!("chat:{id}")}}),
        )
        .await;
        let window = v2_frame(&mut client).await;
        assert_eq!(window.kind, FrameKind::Window, "{}", String::from_utf8_lossy(window.payload()));
        let window: serde_json::Value = window.decode_json().unwrap();
        assert_eq!(window.get("sid"), Some(&json!("c")));
        assert!(
            window.get("rows").and_then(serde_json::Value::as_array).is_some_and(|r| !r.is_empty()),
            "the chat's window holds its rows: {window}"
        );
        v2_send(&mut client, json!({"method":"sub", "params":{"sid":"n", "stream":"chat:nobody"}}))
            .await;
        let refused = v2_frame(&mut client).await;
        let said = String::from_utf8_lossy(refused.payload()).into_owned();
        assert_eq!(refused.kind, FrameKind::Error, "{said}");
        drop(client);
        task.await.unwrap();
    })
    .await
    .unwrap();
}

/// `_acpmux/remote.pipe` as the first line takes the connection, with the bytes after its line;
/// the same request later on is an ordinary request (`cmux_tui_service.rs`).
#[tokio::test]
async fn a_pipe_is_asked_for_on_the_first_line_only() {
    let piped = std::sync::atomic::AtomicBool::new(false);
    let (mut client, server) = tokio::io::duplex(4096);
    let (tx, _rx) = mpsc::channel(8);
    let (last, _last_rx) = oneshot::channel();
    let pipe = r#"{"jsonrpc":"2.0","id":7,"method":"_acpmux/remote.pipe","params":{"machine":"mac","port":7781}}"#;
    client.write_all(format!("{pipe}\nGET / HTTP/1.1\r\n").as_bytes()).await.unwrap();
    let Some(Taken::Pipe(taken)) =
        tokio::time::timeout(WAIT, read_lines(server, tx, last, LIMITS, None, &piped))
            .await
            .unwrap()
    else {
        panic!("the first line did not take the connection")
    };
    assert!(piped.load(std::sync::atomic::Ordering::SeqCst));
    assert_eq!(taken.id, json!(7));
    assert_eq!(taken.params, json!({"machine": "mac", "port": 7781}));
    let mut rest = vec![0u8; 16];
    let mut reader = taken.reader;
    reader.read_exact(&mut rest).await.unwrap();
    assert_eq!(&rest, b"GET / HTTP/1.1\r\n", "the bytes after the line stay the pipe's");

    let piped = std::sync::atomic::AtomicBool::new(false);
    let (mut client, server) = tokio::io::duplex(4096);
    let (tx, mut rx) = mpsc::channel(8);
    let (last, _last_rx) = oneshot::channel();
    client.write_all(format!("{{}}\n{pipe}\n").as_bytes()).await.unwrap();
    drop(client);
    let (taken, ()) = tokio::join!(read_lines(server, tx, last, LIMITS, None, &piped), async {
        assert_eq!(rx.recv().await.as_deref(), Some("{}"));
        assert_eq!(rx.recv().await.as_deref(), Some(pipe));
    });
    assert!(taken.is_none() && !piped.load(std::sync::atomic::Ordering::SeqCst));
}

/// A legacy caller may try a pipe on a fresh socket without checking capabilities.
#[cfg(unix)]
#[tokio::test]
async fn remote_pipe_on_a_fresh_socket_reports_carrier_or_param_errors() {
    use crate::rpc::{Message, method};
    use tokio::io::AsyncBufReadExt;

    let (mut client, server) = tokio::net::UnixStream::pair().unwrap();
    let task = tokio::spawn(super::serve_stream(
        memory_v1(),
        server,
        None,
        false,
        crate::sender_harness::SocketPeer::Unknown,
        None,
    ));
    let request = Message::request(42, method::MUX_REMOTE_PIPE, json!({}));
    client.write_all(request.to_line().as_bytes()).await.unwrap();
    let mut line = String::new();
    tokio::time::timeout(WAIT, tokio::io::BufReader::new(client).read_line(&mut line))
        .await
        .unwrap()
        .unwrap();
    let reply: serde_json::Value = serde_json::from_str(&line).unwrap();
    assert_eq!(reply["id"], 42);
    if cfg!(feature = "hub-carrier") {
        assert_eq!(reply["error"]["code"], -32602, "{reply}");
    } else {
        assert_eq!(reply["error"]["code"], -32000, "{reply}");
        assert_eq!(reply["error"]["data"]["reason"], "carrier.off", "{reply}");
    }
    task.await.unwrap();
}
