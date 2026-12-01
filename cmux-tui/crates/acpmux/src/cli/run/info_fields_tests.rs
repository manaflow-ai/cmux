//! `session info KEY --fields F` (`session_info_fields`): a peer chat's fields its mirrored row
//! holds are read from the row, with no detail read sent to the peer; a field only the detail
//! holds, a parked peer's last-known row, or a chat of this machine reads the detail as before.
//! Counted in `_acpmux/info` requests and reply bytes on a daemon socket in this process.

use super::*;
use crate::rpc::Message;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// What a socket answered: `_acpmux/info` requests with `row: true`, those without (the detail
/// reads a peer serves), and the bytes of the info replies.
#[derive(Default)]
struct Counts {
    row_reads: AtomicUsize,
    detail_reads: AtomicUsize,
    reply_bytes: AtomicUsize,
}

/// A detail as large as the ones peers sent (47-131 KB).
const DETAIL_PAD: usize = 100_000;

/// Serves one client on a new socket: `initialize`, then each `_acpmux/info` from `row` (asked
/// `row: true`) or a detail of [`DETAIL_PAD`] bytes. Returns the socket's client and counts.
async fn serve(row: Value) -> (Arc<Client>, Arc<Counts>, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("daemon.sock");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    let counts = Arc::new(Counts::default());
    let served = counts.clone();
    tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (rd, mut wr) = stream.into_split();
        let mut lines = BufReader::new(rd).lines();
        while let Ok(Some(line)) = lines.next_line().await {
            let Ok(Message::Request { id, method, params }) = Message::parse(&line) else {
                continue;
            };
            let reply = if method == method::MUX_INFO {
                let params = params.unwrap_or(Value::Null);
                let line = if params.get("row") == Some(&Value::Bool(true)) {
                    served.row_reads.fetch_add(1, Ordering::SeqCst);
                    Message::ok(id, row.clone()).to_line()
                } else {
                    served.detail_reads.fetch_add(1, Ordering::SeqCst);
                    let detail = json!({"sessionId": "s1", "name": "lane", "status": "idle",
                                        "pending": [], "log": "x".repeat(DETAIL_PAD)});
                    Message::ok(id, detail).to_line()
                };
                served.reply_bytes.fetch_add(line.len(), Ordering::SeqCst);
                line
            } else {
                Message::ok(id, json!({})).to_line()
            };
            if wr.write_all(reply.as_bytes()).await.is_err() {
                break;
            }
        }
    });
    let client = Client::connect(&socket).await.unwrap();
    (client, counts, dir)
}

fn fields(text: &str) -> Vec<String> {
    crate::cli::select::parse_fields(text).unwrap()
}

fn mirrored_row() -> Value {
    json!({"sessionId": "s1", "name": "lane", "status": "idle", "queued": 0,
           "peer": "coord", "row": true})
}

#[tokio::test]
async fn fields_a_peer_row_holds_send_no_detail_read() {
    // Before: every `--fields` read asked `row: false`, one whole detail from the peer.
    let (client, before, _dir) = serve(mirrored_row()).await;
    session_info(&client, "coord/lane", false).await.unwrap();
    assert_eq!(before.detail_reads.load(Ordering::SeqCst), 1);
    assert!(before.reply_bytes.load(Ordering::SeqCst) > DETAIL_PAD);

    // After: 20 reads of `status,name` (a script's poll) are 20 row reads and no detail read.
    let (client, after, _dir) = serve(mirrored_row()).await;
    for _ in 0..20 {
        let v = session_info_fields(&client, "coord/lane", &fields("status,name")).await.unwrap();
        assert_eq!(v["status"], "idle");
        assert_eq!(v["name"], "lane");
    }
    assert_eq!(after.row_reads.load(Ordering::SeqCst), 20);
    assert_eq!(after.detail_reads.load(Ordering::SeqCst), 0);
    assert!(
        after.reply_bytes.load(Ordering::SeqCst) < 20 * 1_000,
        "{} bytes for 20 row reads",
        after.reply_bytes.load(Ordering::SeqCst)
    );
}

#[tokio::test]
async fn a_field_only_the_detail_holds_reads_the_detail() {
    let (client, counts, _dir) = serve(mirrored_row()).await;
    let v = session_info_fields(&client, "coord/lane", &fields("status,pending")).await.unwrap();
    assert_eq!(v["pending"], json!([]));
    assert_eq!(counts.row_reads.load(Ordering::SeqCst), 1);
    assert_eq!(counts.detail_reads.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_parked_peers_last_known_row_reads_the_detail() {
    let mut row = mirrored_row();
    row["stale"] = json!(true);
    let (client, counts, _dir) = serve(row).await;
    let v = session_info_fields(&client, "coord/lane", &fields("status")).await.unwrap();
    assert!(v.get("stale").is_none(), "{v}");
    assert_eq!(counts.detail_reads.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_chat_of_this_machine_is_read_once() {
    // This daemon's own chat answers its detail whatever `row` says: no second read.
    let (client, counts, _dir) = serve(json!({"sessionId": "s1", "name": "lane", "status": "idle",
                                              "pending": []}))
    .await;
    let v = session_info_fields(&client, "lane", &fields("status,nope")).await.unwrap();
    assert_eq!(v["status"], "idle");
    assert_eq!(counts.row_reads.load(Ordering::SeqCst), 1);
    assert_eq!(counts.detail_reads.load(Ordering::SeqCst), 0);
}
