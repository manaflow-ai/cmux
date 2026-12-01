//! The phone's terminal attach through the real `daemon` service: its one setup
//! write (client info, identify, attach-surface) reaches a cmux-tui-like daemon,
//! and every reply and the attach's replay come back. A daemon that never answers
//! the attach closes the channel with a known code, not a silent end of file.
//! The link, service and Unix socket are real; only the daemon is fake.

use std::sync::Arc;
use std::time::Duration;

use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::pairing::LinkAuth;
use cmux_mobile_host::services::{Peer, serve};
use cmux_mobile_link::{Channel, ChannelEvent, Link, LinkConfig, Role};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

/// Starts a fake cmux-tui at `main.sock`; with `answer_attach` false it never
/// answers `attach-surface`. Returns the daemon task (abort to stop it).
fn fake_daemon(sockets: &std::path::Path, answer_attach: bool) -> tokio::task::JoinHandle<()> {
    let listener = tokio::net::UnixListener::bind(sockets.join("main.sock")).unwrap();
    let tree = json!({"registry_id":"test-registry", "workspaces":[{
        "id":1, "key":"test-workspace", "screens":[{"id":2,"panes":[{
            "id":3,"active_tab":0,"tabs":[{"surface":4,"kind":"terminal"}]
        }]}]
    }]});
    tokio::spawn(async move {
        let mut clients = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let (stream, _) = accepted.unwrap();
                    let tree = tree.clone();
                    clients.spawn(async move {
                        let (read, mut write) = stream.into_split();
                        let mut lines = BufReader::new(read).lines();
                        while let Ok(Some(line)) = lines.next_line().await {
                            let request: Value = serde_json::from_str(&line).unwrap();
                            let mut out = Vec::new();
                            let mut answer = json!({"id":request["id"],"ok":true});
                            match request["cmd"].as_str() {
                                Some("list-workspaces") => answer["data"] = tree.clone(),
                                Some("list-personal") => answer["data"] = json!({"groups":[],"workspaces":[]}),
                                Some("identify") => answer["data"] = json!({"app":"cmux-tui"}),
                                Some("attach-surface") if !answer_attach => continue,
                                Some("attach-surface") => {
                                    out.push(answer.clone());
                                    out.push(json!({"event":"vt-state","surface":4,"cols":54,"rows":38,"data":"AAAA"}));
                                    out.push(json!({"event":"output","surface":4,"data":"aGk="}));
                                }
                                _ if request["operation"] == "sidebar_layout.get" => {
                                    answer["result"] = json!({"sections":[]});
                                }
                                _ => {}
                            }
                            if out.is_empty() {
                                out.push(answer);
                            }
                            for line in out {
                                if write.write_all(format!("{line}\n").as_bytes()).await.is_err() {
                                    return;
                                }
                            }
                        }
                    });
                }
                _ = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    })
}

/// The phone's end of a `daemon` channel served by hostd over a real link.
async fn daemon_channel(sockets: &std::path::Path) -> (Channel, Link, tokio::task::JoinHandle<()>) {
    // ServiceConfig has no Default: AcpmuxTarget has no neutral value (same literal as side_query_latency.rs).
    let config = Arc::new(ServiceConfig /* struct-literal-ok: no Default */ {
        tui_socket_dir: sockets.to_owned(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: vec![],
        acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1/".into(), token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: sockets.join("uploads"),
        chief_socket: None,
        browser: cmux_mobile_host::browser::BrowserConfig::new(None, 1),
        surface: cmux_mobile_host::surface::SurfaceConfig::new(None, 1),
        viewport_sync: None,
    });
    let (phone_stream, mac_stream) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(phone_stream, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(mac_stream, Role::Mac, LinkConfig::default(), None);
    let host = tokio::spawn(async move {
        let incoming = mac.accept().await.unwrap();
        serve(
            config,
            Peer {
                device_id: "test-phone".into(),
                session_id: "test-session".into(),
                video: None,
                session_exposure: None,
                route: None,
                path: None,
                viewport: None,
            },
            Arc::new(LinkAuth::default()),
            incoming,
        )
        .await;
        mac.close("test complete");
    });
    let channel = phone.open("daemon", json!({})).await.unwrap();
    (channel, phone, host)
}

/// The phone's attach setup, in one write, as DaemonTerminalSession sends it.
const SETUP: &str = concat!(
    r#"{"id":1,"cmd":"set-client-info","name":"iPhone","kind":"mobile"}"#,
    "\n",
    r#"{"id":2,"cmd":"identify"}"#,
    "\n",
    r#"{"id":3,"cmd":"attach-surface","surface":4,"cols":54,"rows":38}"#,
    "\n",
);

#[tokio::test]
async fn the_phones_attach_setup_gets_every_reply_and_its_replay() {
    let sockets = tempfile::tempdir().unwrap();
    let daemon = fake_daemon(sockets.path(), true);
    let (mut channel, _phone, host) = daemon_channel(sockets.path()).await;
    channel.send(bytes::Bytes::from_static(SETUP.as_bytes())).await.unwrap();

    let mut buffered = Vec::new();
    let mut seen = Vec::new();
    tokio::time::timeout(Duration::from_secs(5), async {
        while seen.len() < 5 {
            if let Some(end) = buffered.iter().position(|b| *b == b'\n') {
                let line: Value =
                    serde_json::from_slice(&buffered.drain(..=end).collect::<Vec<_>>()).unwrap();
                seen.push(line);
                continue;
            }
            match channel.recv().await {
                Some(ChannelEvent::Data(data)) => buffered.extend_from_slice(&data),
                event => panic!("daemon channel ended mid-attach: {event:?} after {seen:?}"),
            }
        }
    })
    .await
    .unwrap_or_else(|_| panic!("attach lines never all reached the phone: {seen:?}"));

    for id in 1..=3 {
        let reply =
            seen.iter().find(|line| line["id"] == id).unwrap_or_else(|| panic!("no reply {id}: {seen:?}"));
        assert_eq!(reply["ok"], true, "{reply}");
    }
    let replay = seen.iter().find(|line| line["event"] == "vt-state").expect("vt-state replay");
    assert_eq!((replay["cols"].as_u64(), replay["rows"].as_u64()), (Some(54), Some(38)));
    assert!(seen.iter().any(|line| line["event"] == "output"), "{seen:?}");
    daemon.abort();
    host.abort();
}

// Paused: the 30 s bound passes at once. The link's own timers run on the same clock.
#[tokio::test(start_paused = true)]
async fn an_unanswered_attach_closes_with_a_known_code_not_a_silent_eof() {
    let sockets = tempfile::tempdir().unwrap();
    let daemon = fake_daemon(sockets.path(), false);
    let (mut channel, _phone, host) = daemon_channel(sockets.path()).await;
    channel.send(bytes::Bytes::from_static(SETUP.as_bytes())).await.unwrap();

    let close = tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            match channel.recv().await {
                Some(ChannelEvent::Data(_)) => {}
                Some(ChannelEvent::Closed(info)) => return Some(info),
                None => return None,
            }
        }
    })
    .await
    .expect("the channel stayed open past its bound");
    let close = close.expect("the channel ended without a close frame");
    assert_eq!(close.code, "unavailable", "{close:?}");
    assert!(close.reason.contains("no reply"), "{close:?}");
    daemon.abort();
    host.abort();
}
