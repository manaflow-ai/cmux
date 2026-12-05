//! A daemon that accepts and never answers ends a call within the client bound, with the error
//! naming it (a fleet host, 2026-11-29: 515 `acpmux --json ls` behind wedged pid 59317).

use super::*;
use crate::client::Client;
use crate::rpc::method;
use serde_json::{Value, json};
use std::time::Instant;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;

const BOUND: Duration = Duration::from_millis(300);
/// Far past the bound: a call still waiting here hangs as before the bound.
const HANG: Duration = Duration::from_secs(10);

/// A holder that accepts every connection and reads it, answering the hello only when `hello`.
fn fake_holder(listener: UnixListener, hello: bool) {
    tokio::spawn(async move {
        let mut held = Vec::new();
        loop {
            let Ok((stream, _)) = listener.accept().await else { return };
            let (rd, mut wr) = stream.into_split();
            held.push(tokio::spawn(async move {
                let mut lines = BufReader::new(rd).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    let request: Value = serde_json::from_str(&line).unwrap_or_default();
                    if hello && request["method"] == method::INITIALIZE {
                        let reply = json!({"jsonrpc": "2.0", "id": request["id"], "result": {}});
                        let _ = wr.write_all(format!("{reply}\n").as_bytes()).await;
                    }
                }
            }));
        }
    });
}

#[tokio::test]
async fn a_holder_that_accepts_and_never_answers_the_hello_fails_the_call_within_the_bound() {
    set_for_test(Some(Kind::Read), BOUND);
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let socket = dir.path().join("wedged.sock");
    fake_holder(UnixListener::bind(&socket).unwrap(), false);
    let began = Instant::now();
    let result = tokio::time::timeout(HANG, Client::connect(&socket)).await;
    let error = match result {
        Err(_) => panic!("the hello waited {HANG:?} on a holder that never answers"),
        Ok(Ok(_)) => panic!("a holder that never answers gave a client"),
        Ok(Err(e)) => format!("{e:#}"),
    };
    assert!(began.elapsed() < HANG / 2, "took {:?}", began.elapsed());
    assert!(error.contains("daemon not answering"), "{error}");
    assert!(error.contains("wedged?"), "{error}");
    assert!(error.contains(ENV), "{error}");
}

#[tokio::test]
async fn a_read_whose_reply_never_comes_fails_within_the_bound() {
    set_for_test(Some(Kind::Read), BOUND);
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let socket = dir.path().join("half.sock");
    fake_holder(UnixListener::bind(&socket).unwrap(), true);
    let client = Client::connect(&socket).await.expect("the hello is answered");
    let began = Instant::now();
    let result = tokio::time::timeout(HANG, client.request(method::MUX_SESSIONS, json!({}))).await;
    let error = match result {
        Err(_) => panic!("`ls` waited {HANG:?} on a reply that never comes"),
        Ok(Ok(v)) => panic!("no reply was sent, yet got {v}"),
        Ok(Err(e)) => format!("{e:#}"),
    };
    assert!(began.elapsed() < HANG / 2, "took {:?}", began.elapsed());
    assert!(error.contains("daemon not answering"), "{error}");
}

#[tokio::test]
async fn a_long_call_that_is_no_one_shot_read_keeps_waiting_for_its_reply() {
    set_for_test(Some(Kind::Write), BOUND);
    let dir = tempfile::tempdir_in("/tmp").unwrap();
    let socket = dir.path().join("slow.sock");
    fake_holder(UnixListener::bind(&socket).unwrap(), true);
    let client = Client::connect(&socket).await.expect("the hello is answered");
    let waited =
        tokio::time::timeout(BOUND * 4, client.request(method::MUX_SESSIONS, json!({}))).await;
    assert!(waited.is_err(), "a write's reply is not bounded by the read bound: {waited:?}");
}

#[test]
fn the_bound_reads_its_env_value_in_milliseconds_and_defaults_otherwise() {
    assert_eq!(parse(None), DEFAULT);
    assert_eq!(parse(Some("2500")), Duration::from_millis(2500));
    assert_eq!(parse(Some(" 40 ")), Duration::from_millis(40));
    assert_eq!(parse(Some("0")), DEFAULT);
    assert_eq!(parse(Some("soon")), DEFAULT);
}

#[test]
fn the_error_names_the_holder_pid() {
    let e = format!("{:#}", not_answering("the hello", Duration::from_secs(15), Some(59317)));
    assert!(e.contains("pid 59317, wedged?"), "{e}");
}
