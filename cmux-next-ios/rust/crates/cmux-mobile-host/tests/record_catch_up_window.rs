//! Records what a commit's hostd answers to a `catch-up` that carries `workspaces.window`, and to
//! the same request without it, exactly as a phone reads it on the link (every data frame and the
//! close code and reason). The old-hostd fixture
//! (`cmux-tui/crates/cmux-mobile-core/src/catch_up/fixtures/old-hostd-catch-up-window.json`) is
//! this file, added unchanged to the tree of the commit it names, run there:
//!
//! ```sh
//! RECORD_COMMIT=<sha> RECORD_OUT=<dir> cargo test -p cmux-mobile-host --test record_catch_up_window -- --ignored
//! ```
//!
//! Run at a commit with `catch-up-window-v1` it records the new answer instead (the window
//! forwarded), which is what `tests/catch_up.rs` checks.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::control::SessionExposure;
use cmux_mobile_host::pairing::LinkAuth;
use cmux_mobile_host::services::{Peer, serve};
use cmux_mobile_link::{ChannelEvent, Link, LinkConfig, Role};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;
use tokio::sync::watch;
use tokio_tungstenite::tungstenite::Message;

const S1: &str = "00000000-0000-7000-8000-000000000001";

fn fake_daemon(dir: &Path) {
    let listener = UnixListener::bind(dir.join("main.sock")).unwrap();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let (read, mut write) = stream.into_split();
                let mut lines = BufReader::new(read).lines();
                while let Ok(Some(line)) = lines.next_line().await {
                    let request: Value = serde_json::from_str(&line).unwrap();
                    let reply = match request["cmd"].as_str().unwrap() {
                        "list-workspaces" => json!({"id": request["id"], "ok": true, "data": {
                            "tree_revision": "r2",
                            "workspaces": [{"id": "w1", "screens": [{"panes": [{"tabs": [
                                {"id": 7, "title": "shell"}]}]}]}],
                        }}),
                        _ => json!({"id": request["id"], "ok": true}),
                    };
                    let _ = write.write_all(format!("{reply}\n").as_bytes()).await;
                }
            });
        }
    });
}

async fn fake_acpmux() -> String {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/", listener.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            tokio::spawn(async move {
                let Ok(socket) = tokio_tungstenite::accept_async(stream).await else { return };
                let (mut sink, mut source) = socket.split();
                while let Some(Ok(Message::Text(text))) = source.next().await {
                    let request: Value = serde_json::from_str(&text).unwrap();
                    let params = &request["params"];
                    let result = match request["method"].as_str().unwrap() {
                        "_acpmux/info" => json!({"sessionId": params["sessionId"]}),
                        "_acpmux/watch" => json!({"listEpoch": "E", "listSeq": 91, "follow": false,
                            "sessions": [{"sessionId": S1, "title": "one"}]}),
                        "_acpmux/attach" => {
                            let session = params["sessionId"].as_str().unwrap();
                            let events: Vec<Value> = (11..=12)
                                .map(|seq| json!({"seq": seq, "kind": "transcript", "sessionId": session, "msg": {"text": "hi"}}))
                                .collect();
                            json!({"session": {"sessionId": session}, "events": events, "hasMore": true,
                                "lastSeq": 12, "pageThrough": 12})
                        }
                        other => panic!("unexpected {other}"),
                    };
                    let reply = json!({"jsonrpc": "2.0", "id": request["id"], "result": result});
                    let _ = sink.send(Message::Text(reply.to_string().into())).await;
                }
            });
        }
    });
    url
}

fn config(dir: &Path, acpmux_url: String) -> Arc<ServiceConfig> {
    Arc::new(ServiceConfig {
        tui_socket_dir: dir.to_owned(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: vec![],
        acpmux: AcpmuxTarget::Fixed { url: acpmux_url, token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: dir.join("uploads"),
        chief_socket: None,
        browser: cmux_mobile_host::browser::BrowserConfig::new(None, 1),
        surface: cmux_mobile_host::surface::SurfaceConfig::new(None, 1),
        viewport_sync: None,
    })
}

/// Every data frame (as text) and the close (code, reason) the phone side of the link reads.
async fn exchange(config: Arc<ServiceConfig>, request: Value) -> Value {
    let (_tx, rx) = watch::channel(SessionExposure {
        available: true,
        configured: true,
        allowed: Default::default(),
        blocked: Default::default(),
    });
    let (phone_stream, mac_stream) = tokio::io::duplex(1 << 20);
    let link = Link::new(phone_stream, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(mac_stream, Role::Mac, LinkConfig::default(), None);
    tokio::spawn(async move {
        let Some(incoming) = mac.accept().await else { return };
        let peer = Peer {
            device_id: "phone-1".into(),
            session_id: "s".into(),
            video: None,
            session_exposure: Some(rx),
            path: None,
            viewport: None,
            route: None,
        };
        serve(config, peer, Arc::new(LinkAuth::default()), incoming).await;
        let _mac = mac;
    });
    let mut channel = link.open("catch-up", request.clone()).await.unwrap();
    let mut frames = Vec::new();
    let close = tokio::time::timeout(Duration::from_secs(20), async {
        loop {
            match channel.recv().await {
                Some(ChannelEvent::Data(data)) => {
                    frames.push(Value::String(String::from_utf8(data.to_vec()).unwrap()))
                }
                Some(ChannelEvent::Closed(info)) => return json!({"code": info.code, "reason": info.reason}),
                None => return json!({"code": null, "reason": null}),
            }
        }
    })
    .await
    .expect("closed in time");
    json!({"request": request, "frames": frames, "close": close})
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "records the old-hostd fixture; run it at the commit to record (see the module doc)"]
async fn record() {
    let commit = std::env::var("RECORD_COMMIT").expect("RECORD_COMMIT");
    let out = std::env::var("RECORD_OUT").expect("RECORD_OUT");
    let dir = tempfile::tempdir().unwrap();
    fake_daemon(dir.path());
    let url = fake_acpmux().await;
    let window = json!({"limit": 40, "count": 0, "prefix": [], "rows": []});
    let with_keys = json!({"v": 1, "wake": "foreground", "budgetBytes": 65536,
        "workspaces": {"known": {}, "limit": 40, "window": window}, "chatList": {},
        "chats": [{"sessionId": S1, "lastSeq": 0, "first": "screenful"}]});
    let mut without = with_keys.clone();
    without["workspaces"].as_object_mut().unwrap().remove("window");
    without["workspaces"].as_object_mut().unwrap().remove("limit");
    let first = exchange(config(dir.path(), url.clone()), with_keys).await;
    let retry = exchange(config(dir.path(), url), without).await;
    let source = include_str!("../src/catch_up.rs");
    let fixture = json!({
        "fixture": "the base commit's hostd answering a catch-up that carries workspaces.window, then the same request without it",
        "recorded_from": {
            "commit": commit,
            "crate": "cmux-mobile-host",
            "path": "services::serve, link service catch-up, read on the phone side of a Link",
            "catch_up_rs_bytes": source.len(),
        },
        "exchanges": [first, retry],
    });
    let text = serde_json::to_string_pretty(&fixture).unwrap() + "\n";
    std::fs::write(Path::new(&out).join("old-hostd-catch-up-window.json"), &text).unwrap();
    println!("{text}");
}
