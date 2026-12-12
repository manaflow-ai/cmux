use super::*;
use std::sync::Mutex;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn line(value: Value) -> Vec<u8> {
    let mut bytes = serde_json::to_vec(&value).unwrap();
    bytes.push(b'\n');
    bytes
}

#[test]
fn a_run_command_is_recorded_with_its_command_and_reply() {
    let mut tap = Tap::default();
    tap.from_viewer(&line(serde_json::json!({
        "cmd": "create-workspace", "id": 4, "name": "on linux-desktop", "initial_command": "uname -a"
    })));
    assert!(tap.take().is_empty(), "waits for its reply");
    tap.from_daemon(&line(serde_json::json!({"id": 4, "ok": true, "data": {}})));
    assert_eq!(
        tap.take(),
        vec![Entry {
            verb: "create-workspace".into(),
            action: "command",
            command: Some("uname -a".into()),
            result: "ok",
            code: None,
        }]
    );
}

#[test]
fn an_open_terminal_with_no_command_is_terminal_opened() {
    let mut tap = Tap::default();
    tap.from_viewer(&line(serde_json::json!({"cmd": "new-tab", "id": "a"})));
    tap.from_daemon(&line(
        serde_json::json!({"id": "a", "ok": false, "error": {"code": "no_pane"}}),
    ));
    let got = tap.take();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].action, "terminal_opened");
    assert_eq!(got[0].result, "error");
    assert_eq!(got[0].code.as_deref(), Some("no_pane"));
}

#[test]
fn other_verbs_and_typed_keys_are_not_recorded() {
    let mut tap = Tap::default();
    tap.from_viewer(&line(serde_json::json!({"cmd": "list-workspaces", "id": 1})));
    tap.from_viewer(&line(
        serde_json::json!({"cmd": "send-text", "id": 2, "text": "rm -rf /tmp/x\r"}),
    ));
    tap.from_daemon(&line(serde_json::json!({"id": 1, "ok": true})));
    assert!(tap.finish().is_empty());
}

#[test]
fn lines_split_across_writes_and_many_per_write_are_read() {
    let mut tap = Tap::default();
    let mut both = line(serde_json::json!({"cmd": "split", "id": 1, "command": ["ls", "-la"]}));
    both.extend(line(serde_json::json!({"cmd": "new-pane", "id": 2})));
    let (head, rest) = both.split_at(7);
    tap.from_viewer(head);
    tap.from_viewer(rest);
    let reply = line(serde_json::json!({"id": 2, "ok": true}));
    let (a, b) = reply.split_at(3);
    tap.from_daemon(a);
    tap.from_daemon(b);
    let done = tap.finish();
    assert_eq!(done.len(), 2);
    assert_eq!((done[0].action, done[0].result), ("terminal_opened", "ok"));
    assert_eq!(done[1].command.as_deref(), Some("ls -la"));
    assert_eq!(done[1].result, "no_reply");
}

#[test]
fn a_request_with_no_id_is_recorded_as_sent() {
    let mut tap = Tap::default();
    tap.from_viewer(&line(serde_json::json!({"cmd": "create-terminal", "command": "top"})));
    let got = tap.take();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].result, "sent");
}

#[test]
fn an_overlong_line_is_carried_unread_and_the_next_one_is_read() {
    let mut tap = Tap::default();
    let mut big = br#"{"cmd":"create-workspace","command":""#.to_vec();
    big.extend(std::iter::repeat_n(b'x', LINE_MAX));
    big.extend(br#""}"#);
    big.push(b'\n');
    tap.from_viewer(&big);
    tap.from_viewer(&line(serde_json::json!({"cmd": "new-tab"})));
    let got = tap.finish();
    assert_eq!(got.len(), 1);
    assert_eq!(got[0].verb, "new-tab");
}

#[test]
fn a_long_command_is_cut_and_pending_requests_are_bounded() {
    let mut tap = Tap::default();
    let long = "y".repeat(COMMAND_MAX * 2);
    tap.from_viewer(&line(
        serde_json::json!({"cmd": "create-workspace", "id": 0, "command": long}),
    ));
    for id in 1..=PENDING_MAX {
        tap.from_viewer(&line(serde_json::json!({"cmd": "new-tab", "id": id})));
    }
    let dropped = tap.take();
    assert_eq!(dropped.len(), 1, "the oldest gives way");
    assert_eq!(dropped[0].command.as_deref().map(str::len), Some(COMMAND_MAX));
    assert_eq!(dropped[0].result, "no_reply");
    assert_eq!(tap.finish().len(), PENDING_MAX);
}

#[test]
fn the_hub_body_names_the_asking_machine() {
    let entry = Entry {
        verb: "create-workspace".into(),
        action: "command",
        command: Some("uname -a".into()),
        result: "ok",
        code: None,
    };
    assert_eq!(
        hub_body("Studio", &entry),
        serde_json::json!({
            "verb": "create-workspace", "action": "command", "command": "uname -a",
            "result": "ok", "viewerMachine": "Studio"
        })
    );
}

#[tokio::test]
async fn the_tapped_socket_carries_bytes_unchanged_and_posts_on_reply_and_on_drop() {
    let posted: Arc<Mutex<Vec<(String, Entry)>>> = Arc::default();
    let sink = Sink {
        by: "Studio".into(),
        post: Arc::new({
            let posted = posted.clone();
            move |by, entries| {
                let mut posted = posted.lock().unwrap();
                posted.extend(entries.into_iter().map(|e| (by.to_owned(), e)));
            }
        }),
    };
    let (daemon, ours) = tokio::io::duplex(1024);
    let mut tapped = Tapped::new(ours, sink);
    let (mut daemon_read, mut daemon_write) = tokio::io::split(daemon);

    let ask = line(serde_json::json!({"cmd": "create-workspace", "id": 9, "command": "uptime"}));
    tapped.write_all(&ask).await.unwrap();
    let mut seen = vec![0u8; ask.len()];
    daemon_read.read_exact(&mut seen).await.unwrap();
    assert_eq!(seen, ask, "the daemon gets the request as sent");

    let reply = line(serde_json::json!({"id": 9, "ok": true}));
    daemon_write.write_all(&reply).await.unwrap();
    let mut back = vec![0u8; reply.len()];
    tapped.read_exact(&mut back).await.unwrap();
    assert_eq!(back, reply, "the viewer gets the reply as sent");
    assert_eq!(posted.lock().unwrap().len(), 1);

    tapped.write_all(&line(serde_json::json!({"cmd": "new-tab", "id": 10}))).await.unwrap();
    drop(tapped);
    let posted = posted.lock().unwrap();
    assert_eq!(posted.len(), 2);
    assert_eq!(posted[0].0, "Studio");
    assert_eq!(posted[0].1.command.as_deref(), Some("uptime"));
    assert_eq!(posted[1].1.result, "no_reply");
}
