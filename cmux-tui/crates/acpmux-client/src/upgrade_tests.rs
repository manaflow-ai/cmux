use super::super::{Change, Client};
use serde_json::Value;

/// The daemon tells every v1 connection of a catalog change, and a connection is v1 until its
/// upgrade is read: a chat list opened just then was refused with "invalid upgrade reply".
#[test]
fn notifications_before_the_upgrade_reply_are_skipped() {
    let notice = "{\"jsonrpc\":\"2.0\",\"method\":\"catalog.changed\",\"params\":{}}\n";
    let granted = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"upgrade\":true}}\n";
    let refused = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601}}\ntail";
    for piece in [1, 7, usize::MAX] {
        let upgraded = |answer: &str| {
            let mut client = Client::<Value>::new(["list"]);
            client.connected();
            client.take_send().unwrap();
            let sent = format!("{notice}{notice}{answer}");
            for bytes in sent.as_bytes().chunks(piece.min(sent.len())) {
                client.received(bytes);
            }
            client
        };
        let mut client = upgraded(granted);
        assert_eq!(client.next_change(), None);
        assert!(client.take_send().is_some(), "an accepted upgrade queues the hello");
        assert!(upgraded(refused).is_fallback());
    }
}

/// Only a notification by its form is skipped, and only so many: anything else in the reply's
/// place ends the connection, and the error names what it was.
#[test]
fn a_wrong_upgrade_reply_still_fails_and_names_its_kind() {
    let notice = "{\"jsonrpc\":\"2.0\",\"method\":\"catalog.changed\",\"params\":{}}\n";
    let cases = [
        (notice.repeat(33), "too many notifications before it"),
        ("[]\n".to_owned(), "not a JSON-RPC message"),
        ("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"x\"}\n".to_owned(), "a message with a method"),
        ("{\"method\":\"x\"}\n".to_owned(), "a message with a method"),
        (
            "{\"jsonrpc\":\"2.0\",\"method\":\"x\",\"result\":{}}\n".to_owned(),
            "a message with a method",
        ),
        (
            "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"upgrade\":true}}\n".to_owned(),
            "an answer to another request",
        ),
        (
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n".to_owned(),
            "a result without the upgrade",
        ),
        ("{\"jsonrpc\":\"2.0\",\"id\":1}\n".to_owned(), "neither a result nor an error"),
    ];
    for (sent, kind) in cases {
        let mut client = Client::<Value>::new(["list"]);
        client.connected();
        client.received(sent.as_bytes());
        let Some(Change::Error { code, .. }) = client.next_change() else {
            panic!("{sent} was taken")
        };
        assert_eq!(code, format!("invalid upgrade reply: {kind}"));
        assert!(client.is_closed());
    }
}

/// A daemon that sends a notification and then nothing is given up on.
#[cfg(feature = "tokio")]
#[tokio::test(start_paused = true)]
async fn an_upgrade_answered_only_by_notifications_ends_at_its_deadline() {
    use tokio::io::{AsyncWriteExt, duplex, sink};
    let (mut input, reader) = duplex(4096);
    input
        .write_all(b"{\"jsonrpc\":\"2.0\",\"method\":\"catalog.changed\",\"params\":{}}\n")
        .await
        .unwrap();
    let Err(error) = crate::tokio_list::open(reader, sink()).await else { panic!("upgraded") };
    assert_eq!(error.kind(), std::io::ErrorKind::TimedOut);
}
