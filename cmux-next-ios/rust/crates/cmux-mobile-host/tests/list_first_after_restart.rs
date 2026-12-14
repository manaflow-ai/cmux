//! The Workspaces list read of a phone that links right after the Mac app restarted
//! (2026-12-11, 13:04 PST: 67.6 s for a list that took 6.6 s on the next launch).
//!
//! The link, the host's `daemon` and `acpmux` services, the Unix socket and the WebSocket are
//! real. The daemon and acpmux are fakes that send what the host log of that minute counted:
//! a list of about 1.1 MB in pages, and on the chat channel two chat-list replies (289 KB on
//! the link), a watch reply (53 KB) and a row for each of 366 chats (709 KB), a third of them
//! said twice. The link's two streams (main, and the input lane the list's own channel rides)
//! share one shaped path, 107 kB/s as measured in that minute.
//!
//! `the_list_comes_first_after_a_restart` runs unchanged on a host without the hold: there the
//! rows reach the phone while it reads the list and the test fails. The `#[ignore]`d one prints
//! the same with the minute's other 4.3 MB (the Chief channels) on the link, for the report.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ServiceConfig};
use cmux_mobile_host::pairing::LinkAuth;
use cmux_mobile_host::services::{Peer, serve};
use cmux_mobile_link::{Channel, ChannelEvent, Lane, Link, LinkConfig, Role};
use futures_util::{SinkExt as _, StreamExt as _};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message as WsMessage;

/// What the path carried in the measured minute: 16.6 kB/s of list and 90.5 kB/s of chat.
const LINK_BYTES_A_SECOND: f64 = 107_000.0;
/// The list's share of the path while the main stream is busy too, as measured.
const MEASURED_SHARE: f64 = 16.6 / 107.1;
const CHATS: u64 = 366;
/// A row's bytes on the link (709 KB over 366 rows; the rig does not compress).
const ROW_BYTES: usize = 1938;
const PAGES: u64 = 16;
const PAGE_BYTES: usize = 70_000;
const CHAT_LIST_REPLY_BYTES: usize = 144_600;
const WATCH_REPLY_BYTES: usize = 52_600;
const CHIEF_BYTES: usize = 4_300_000;

fn padded(mut value: Value, bytes: usize) -> String {
    let bare = value.to_string().len() + r#","pad":"""#.len();
    value["pad"] = Value::String("x".repeat(bytes.saturating_sub(bare)));
    value.to_string()
}

fn row(chat: u64, seq: u64) -> String {
    let id = format!("chat-{chat:03}");
    let mut text = json!({"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{
        "sessionId":id,"kind":"row","seq":seq,"session":{"sessionId":id,"status":"idle","pendingPermissions":0}}});
    let bare = text.to_string().len() + r#","pad":"""#.len();
    text["params"]["pad"] = Value::String("x".repeat(ROW_BYTES.saturating_sub(bare)));
    text.to_string()
}

/// One path both of the link's streams cross: `LINK_BYTES_A_SECOND` in all, the input lane's
/// part of it `share` while the main stream has bytes to send too.
struct Path {
    share: f64,
    busy: [AtomicBool; 2],
}

const MAIN: usize = 0;
const INPUT: usize = 1;

async fn shaped<R, W>(path: Arc<Path>, stream: usize, mut from: R, mut to: W)
where
    R: AsyncRead + Unpin,
    W: AsyncWrite + Unpin,
{
    let mut chunk = vec![0u8; 1024];
    let mut next = Instant::now();
    loop {
        let read = match tokio::time::timeout(Duration::from_millis(5), from.read(&mut chunk)).await {
            Ok(read) => read,
            Err(_) => {
                if let Some(busy) = path.busy.get(stream) {
                    busy.store(false, Ordering::SeqCst);
                }
                from.read(&mut chunk).await
            }
        };
        let Ok(read) = read else { return };
        if read == 0 {
            return;
        }
        if let Some(busy) = path.busy.get(stream) {
            busy.store(true, Ordering::SeqCst);
        }
        let other = path.busy.get(1 - stream).is_some_and(|busy| busy.load(Ordering::SeqCst));
        let part = match (other, stream) {
            (false, _) => 1.0,
            (true, INPUT) => path.share,
            (true, _) => 1.0 - path.share,
        };
        next = next.max(Instant::now()) + Duration::from_secs_f64(read as f64 / (LINK_BYTES_A_SECOND * part));
        tokio::time::sleep_until(next).await;
        let Some(bytes) = chunk.get(..read) else { return };
        if to.write_all(bytes).await.is_err() {
            return;
        }
    }
}

#[derive(Clone, Copy, Debug)]
struct Scene {
    /// The chat channel opens with `listFirst: false`: a host that holds rows for the list does
    /// not, as a host without the hold.
    hold: bool,
    /// The restart's rows and replies on the chat channel.
    burst: bool,
    /// The minute's other 4.3 MB, on a channel of its own.
    chief: bool,
    share: f64,
    /// The list's channel stays open after its last page, as the phone's does: it goes on from
    /// there with the list's changes.
    stays_open: bool,
}

#[derive(Debug, Default)]
struct Outcome {
    /// From the link's first request to the last page of the list.
    list: Duration,
    /// Bytes the phone had of each channel when the list was whole.
    list_bytes: usize,
    chat_bytes_then: usize,
    chief_bytes_then: usize,
    rows_then: usize,
    /// When the first and the last row came, from the link's first request.
    first_row: Option<Duration>,
    last_row: Option<Duration>,
    /// Each chat's last row's `seq`.
    rows: HashMap<String, u64>,
    rows_got: usize,
    chat_bytes: usize,
}

/// A fake acpmux: the first connection is the chat channel's, the second the Chief stand-in's.
async fn acpmux(listener: tokio::net::TcpListener, scene: Scene) {
    let mut order = 0;
    loop {
        let Ok((stream, _)) = listener.accept().await else { return };
        order += 1;
        let chat = order == 1;
        tokio::spawn(async move {
            let Ok(mut socket) = tokio_tungstenite::accept_async(stream).await else { return };
            let mut out = Vec::new();
            if chat && scene.burst {
                // What the phone asks at connect, answered: two chat lists and a watch.
                for id in [101, 102] {
                    out.push(padded(json!({"jsonrpc":"2.0","id":id,"result":{}}), CHAT_LIST_REPLY_BYTES));
                }
                out.push(padded(json!({"jsonrpc":"2.0","id":103,"result":{}}), WATCH_REPLY_BYTES));
                // acpmux restored its chats: a row for each, a third of them said again.
                for chat in 0..CHATS {
                    out.push(row(chat, chat));
                    if chat.is_multiple_of(3) {
                        out.push(row(chat, 1000 + chat));
                    }
                }
            } else if !chat {
                let mut left = CHIEF_BYTES;
                while left > 0 {
                    let bytes = left.min(64_000);
                    out.push(padded(json!({"jsonrpc":"2.0","method":"test/chief","params":{}}), bytes));
                    left -= bytes;
                }
            }
            out.push(json!({"jsonrpc":"2.0","method":"test/end","params":{}}).to_string());
            for text in out {
                if socket.send(WsMessage::Text(text.into())).await.is_err() {
                    return;
                }
            }
            while socket.next().await.is_some() {}
        });
    }
}

/// A fake daemon: a `list-workspaces` request is answered with one page of the list.
async fn daemon(listener: tokio::net::UnixListener) {
    loop {
        let Ok((stream, _)) = listener.accept().await else { return };
        tokio::spawn(async move {
            let (read, mut write) = stream.into_split();
            let mut lines = BufReader::new(read).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let Ok(request) = serde_json::from_str::<Value>(&line) else { continue };
                let answer = if request["cmd"] == "list-workspaces" {
                    let page = request["after"].as_u64().map_or(0, |after| after);
                    let next = (page + 1 < PAGES).then_some(page + 1);
                    padded(
                        json!({"id":request["id"],"ok":true,"data":{"snapshot":"s-1","next":next}}),
                        PAGE_BYTES,
                    )
                } else {
                    json!({"id":request["id"],"ok":true,"data":{}}).to_string()
                };
                if write.write_all(format!("{answer}\n").as_bytes()).await.is_err() {
                    return;
                }
            }
        });
    }
}

struct Lines {
    channel: Channel,
    buffered: Vec<u8>,
    bytes: Arc<AtomicUsize>,
}

impl Lines {
    async fn next(&mut self) -> Option<Value> {
        loop {
            if let Some(end) = self.buffered.iter().position(|b| *b == b'\n') {
                let line = self.buffered.drain(..=end).collect::<Vec<_>>();
                return serde_json::from_slice(&line).ok();
            }
            match self.channel.recv().await {
                Some(ChannelEvent::Data(data)) => {
                    self.bytes.fetch_add(data.len(), Ordering::SeqCst);
                    self.buffered.extend_from_slice(&data);
                }
                _ => return None,
            }
        }
    }

    async fn ask(&mut self, request: Value) -> Value {
        self.channel.send(Bytes::from(format!("{request}\n"))).await.unwrap();
        loop {
            let line = self.next().await.expect("the daemon channel closed");
            if line["id"] == request["id"] {
                return line;
            }
        }
    }
}

/// One scene, or a panic that says so when it does not end.
async fn run(scene: Scene, session: &str) -> Outcome {
    match tokio::time::timeout(Duration::from_secs(300), scene_run(scene, session)).await {
        Ok(outcome) => outcome,
        Err(_) => panic!("{session} did not end in 300 s: {scene:?}"),
    }
}

async fn scene_run(scene: Scene, session: &str) -> Outcome {
    let sockets = tempfile::tempdir().unwrap();
    let unix = tokio::net::UnixListener::bind(sockets.path().join("main.sock")).unwrap();
    let tcp = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/", tcp.local_addr().unwrap());
    let mut tasks = vec![tokio::spawn(daemon(unix)), tokio::spawn(acpmux(tcp, scene))];
    let config = Arc::new(ServiceConfig {
        tui_socket_dir: sockets.path().to_owned(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: vec![],
        acpmux: AcpmuxTarget::Fixed { url, token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: sockets.path().join("uploads"),
        chief_socket: None,
        browser: cmux_mobile_host::browser::BrowserConfig::new(None, 1),
        surface: cmux_mobile_host::surface::SurfaceConfig::new(None, 1),
    });
    // Two streams, one path: what the Mac sends on either crosses the same shaped link.
    let path = Arc::new(Path { share: scene.share, busy: [AtomicBool::new(false), AtomicBool::new(false)] });
    let mut ends = Vec::new();
    for stream in [MAIN, INPUT] {
        let (phone_end, phone_far) = tokio::io::duplex(64 * 1024);
        let (mac_far, mac_end) = tokio::io::duplex(64 * 1024);
        let (mut phone_far_read, phone_far_write) = tokio::io::split(phone_far);
        let (mac_far_read, mut mac_far_write) = tokio::io::split(mac_far);
        tasks.push(tokio::spawn(async move {
            let _ = tokio::io::copy(&mut phone_far_read, &mut mac_far_write).await;
        }));
        tasks.push(tokio::spawn(shaped(Arc::clone(&path), stream, mac_far_read, phone_far_write)));
        ends.push((phone_end, mac_end));
    }
    let (phone_input, mac_input) = ends.pop().unwrap();
    let (phone_main, mac_main) = ends.pop().unwrap();
    let phone = Link::new(phone_main, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(mac_main, Role::Mac, LinkConfig::default(), None);
    phone.attach_input_lane(phone_input);
    mac.attach_input_lane(mac_input);
    let peer = Peer {
        device_id: "test-phone".into(),
        session_id: session.into(),
        video: None,
        session_exposure: None,
    };
    // As the host does: every channel the phone opens is served on a task of its own.
    let host = tokio::spawn(async move {
        let auth = Arc::new(LinkAuth::default());
        while let Some(incoming) = mac.accept().await {
            tokio::spawn(serve(Arc::clone(&config), peer.clone(), Arc::clone(&auth), incoming));
        }
        mac.close("test complete");
    });

    let began = Instant::now();
    let list_bytes = Arc::new(AtomicUsize::new(0));
    let chat_bytes = Arc::new(AtomicUsize::new(0));
    let chief_bytes = Arc::new(AtomicUsize::new(0));
    // The link's setup on the shared channel: the list's first page among it, as the app asks.
    let shared = phone.open("daemon", json!({})).await.unwrap();
    let mut shared = Lines { channel: shared, buffered: Vec::new(), bytes: Arc::clone(&list_bytes) };
    eprintln!("LIST_FIRST_STEP {session} shared channel open");
    let first = shared.ask(json!({"id":"setup","cmd":"list-workspaces","known":{},"limit":65536})).await;
    assert!(first["data"]["next"].is_u64(), "the list has more pages: {}", first["data"]["next"]);

    // The chat channel, and the Chief stand-in's, each read to its end.
    let mut readers = Vec::new();
    let mut opened = Vec::new();
    if scene.burst || scene.chief {
        opened.push((json!({"listFirst": scene.hold}), Arc::clone(&chat_bytes)));
    }
    if scene.chief {
        opened.push((json!({"listFirst": false, "rowPaceMs": 0}), Arc::clone(&chief_bytes)));
    }
    let rows = Arc::new(std::sync::Mutex::new(Vec::<(Duration, String, u64)>::new()));
    let whole = Arc::new(AtomicBool::new(false));
    for (args, bytes) in opened {
        let mut channel = phone.open("acpmux", args).await.unwrap();
        let rows = Arc::clone(&rows);
        let whole = Arc::clone(&whole);
        let (hello, said) = tokio::sync::oneshot::channel();
        readers.push(tokio::spawn(async move {
            let mut hello = Some(hello);
            let mut ended = false;
            loop {
                // After acpmux's last message and the list, the rows the host still holds: until
                // none came for 3 s.
                let event = match tokio::time::timeout(Duration::from_secs(3), channel.recv()).await {
                    Ok(event) => event,
                    Err(_) if ended && whole.load(Ordering::SeqCst) => return,
                    Err(_) => continue,
                };
                let Some(ChannelEvent::Data(data)) = event else { return };
                if let Some(hello) = hello.take() {
                    let _ = hello.send(());
                }
                bytes.fetch_add(data.len(), Ordering::SeqCst);
                if data.len() > 8 * 1024 {
                    continue;
                }
                let Ok(value) = serde_json::from_slice::<Value>(&data) else { continue };
                match value["method"].as_str() {
                    Some("test/end") => ended = true,
                    Some("_acpmux/session_changed") => {
                        let chat = value["params"]["sessionId"].as_str().unwrap_or_default().to_owned();
                        let seq = value["params"]["seq"].as_u64().unwrap_or_default();
                        rows.lock().unwrap().push((began.elapsed(), chat, seq));
                    }
                    _ => {}
                }
            }
        }));
        // The first connection to acpmux is the chat channel's: the next opens after it.
        let _ = tokio::time::timeout(Duration::from_secs(10), said).await;
    }

    eprintln!("LIST_FIRST_STEP {session} chat channels open at {:?}", began.elapsed());
    // The list's own channel: its snapshot's first page, then page after page, then it closes.
    let lane = phone.open_on("daemon", json!({}), Lane::Input).await.unwrap();
    assert!(lane.sender.on_input_stream(), "the list's channel rides the input lane");
    let mut lane = Lines { channel: lane, buffered: Vec::new(), bytes: Arc::clone(&list_bytes) };
    let mut page =
        lane.ask(json!({"id":"p0","cmd":"list-workspaces","limit":65536,"snapshot":true,"known":{}})).await;
    while let Some(next) = page["data"]["next"].as_u64() {
        page = lane
            .ask(json!({"id":format!("p{next}"),"cmd":"list-workspaces","limit":65536,"after":next,"snapshot":"s-1"}))
            .await;
    }
    let mut outcome = Outcome {
        list: began.elapsed(),
        list_bytes: list_bytes.load(Ordering::SeqCst),
        chat_bytes_then: chat_bytes.load(Ordering::SeqCst),
        chief_bytes_then: chief_bytes.load(Ordering::SeqCst),
        rows_then: rows.lock().unwrap().len(),
        ..Outcome::default()
    };
    eprintln!("LIST_FIRST_STEP {session} list whole at {:?}", began.elapsed());
    let kept = if scene.stays_open {
        // As the app does within a tenth of a second: the list's next request, same channel.
        let next = json!({"id":"next","cmd":"list-workspaces","known":{"revision":1},"limit":65536});
        lane.channel.send(Bytes::from(format!("{next}\n"))).await.unwrap();
        Some(lane)
    } else {
        lane.channel.close("eof", "the list is whole").await;
        None
    };
    whole.store(true, Ordering::SeqCst);

    for reader in readers {
        let _ = tokio::time::timeout(Duration::from_secs(240), reader).await;
    }
    eprintln!("LIST_FIRST_STEP {session} readers ended at {:?}", began.elapsed());
    let rows = rows.lock().unwrap().clone();
    outcome.rows_got = rows.len();
    outcome.first_row = rows.first().map(|(at, ..)| *at);
    outcome.last_row = rows.last().map(|(at, ..)| *at);
    for (_, chat, seq) in rows {
        let last = outcome.rows.entry(chat.clone()).or_insert(seq);
        assert!(*last <= seq, "{chat}: an older row came after a newer one ({last} then {seq})");
        *last = seq;
    }
    outcome.chat_bytes = chat_bytes.load(Ordering::SeqCst);
    drop(kept);
    phone.close("test complete");
    let _ = tokio::time::timeout(Duration::from_secs(5), host).await;
    for task in tasks {
        task.abort();
    }
    outcome
}

fn say(name: &str, scene: Scene, outcome: &Outcome) {
    println!(
        "LIST_FIRST {name} hold={} burst={} chief={} share={:.3} list_ms={} list_bytes={} chat_bytes_at_list_whole={} \
         chief_bytes_at_list_whole={} rows_at_list_whole={} rows_got={} chats_with_a_row={} first_row_ms={:?} \
         last_row_ms={:?} chat_bytes={}",
        scene.hold,
        scene.burst,
        scene.chief,
        scene.share,
        outcome.list.as_millis(),
        outcome.list_bytes,
        outcome.chat_bytes_then,
        outcome.chief_bytes_then,
        outcome.rows_then,
        outcome.rows_got,
        outcome.rows.len(),
        outcome.first_row.map(|at| at.as_millis()),
        outcome.last_row.map(|at| at.as_millis()),
        outcome.chat_bytes,
    );
}

fn every_chat_has_its_newest_row(outcome: &Outcome) {
    assert_eq!(outcome.rows.len() as u64, CHATS, "a chat's row was lost");
    for chat in 0..CHATS {
        let newest = if chat.is_multiple_of(3) { 1000 + chat } else { chat };
        assert_eq!(outcome.rows.get(&format!("chat-{chat:03}")), Some(&newest), "chat-{chat:03}");
    }
}

/// The restart's chat burst and the list on the measured path: with the hold, no row reaches
/// the phone before the list is whole, the list takes about what it takes alone, and afterwards
/// every chat has its newest row.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_list_comes_first_after_a_restart() {
    let alone = Scene { hold: true, burst: false, chief: false, share: MEASURED_SHARE, stays_open: false };
    let quiet = run(alone, "list-first-alone").await;
    say("alone", alone, &quiet);
    let held = Scene { burst: true, ..alone };
    let after = run(held, "list-first-held").await;
    say("held", held, &after);
    // What a host without the hold does (this host, told not to hold): the rig starves the list.
    let unheld = Scene { hold: false, ..held };
    let before = run(unheld, "list-first-unheld").await;
    say("unheld", unheld, &before);
    every_chat_has_its_newest_row(&before);
    assert!(before.rows_then > 0, "without the hold the rows cross while the list is read");
    assert!(
        before.list > quiet.list.mul_f64(1.8),
        "the rig no longer starves the list: {:?} with the burst, {:?} alone",
        before.list,
        quiet.list
    );

    assert_eq!(after.rows_then, 0, "rows of chats that are not open came before the list was whole");
    assert!(
        after.first_row.is_some_and(|at| at >= after.list),
        "a row came at {:?}, the list was whole at {:?}",
        after.first_row,
        after.list
    );
    every_chat_has_its_newest_row(&after);
    assert_eq!(after.rows_got as u64, CHATS, "one row a chat: the ones said twice were replaced");
    // The chat-list and watch replies the phone asked for still share the link: 342 KB.
    assert!(
        after.list < quiet.list.mul_f64(1.6),
        "the list took {:?} behind the restart's rows, {:?} alone",
        after.list,
        quiet.list
    );
    assert!(after.list < before.list.mul_f64(0.8), "{:?} held, {:?} not held", after.list, before.list);
}

/// The phone keeps the list's channel open after the snapshot's last page (it reads the list's
/// changes there from then on): the held rows go when the phone has that page and asks again,
/// not when the channel closes. Before this they waited out the hold's longest wait, 45 s (2026-12-12, a real pair:
/// `held_ms=45003`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_rows_go_at_the_last_page_when_the_list_s_channel_stays_open() {
    let scene = Scene { hold: true, burst: true, chief: false, share: MEASURED_SHARE, stays_open: true };
    let outcome = run(scene, "list-first-stays-open").await;
    say("stays-open", scene, &outcome);
    assert_eq!(outcome.rows_then, 0, "rows of chats that are not open came before the list was whole");
    every_chat_has_its_newest_row(&outcome);
    let first = outcome.first_row.expect("the held rows came");
    assert!(first >= outcome.list, "a row came at {first:?}, the list was whole at {:?}", outcome.list);
    assert!(
        first < outcome.list + Duration::from_secs(2),
        "the first held row came {:?} after the list was whole at {:?}",
        first - outcome.list,
        outcome.list
    );
}

/// The whole measured minute, the Chief channels' 4.3 MB included, with and without the hold,
/// on the measured split and on an even one. Prints; run with `--ignored --nocapture`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "a measurement: four runs of about a minute each"]
async fn the_measured_minute_with_and_without_the_hold() {
    for (name, share) in [("measured", MEASURED_SHARE), ("even", 0.5)] {
        for hold in [false, true] {
            for chief in [true, false] {
                let scene = Scene { hold, burst: true, chief, share, stays_open: false };
                let outcome = run(scene, &format!("list-first-{name}-{hold}-{chief}")).await;
                say(name, scene, &outcome);
            }
        }
        let alone = Scene { hold: true, burst: false, chief: false, share, stays_open: false };
        let outcome = run(alone, &format!("list-first-{name}-alone")).await;
        say(name, alone, &outcome);
    }
}
