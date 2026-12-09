//! T45: hostd marks a phone's daemon connection as a remote device's lane before any line of the
//! phone's reaches the daemon. The daemon keeps incognito workspaces off remote devices
//! (cmux-tui `incognito_remote.rs`) and judges each line when it reads it, but it runs
//! `set-client-info` later, on the connection's queue; a phone that never sent `remote: true`, or
//! whose next line was read before its `set-client-info` ran, was treated as the Mac's own view.
//!
//! The link, the `daemon` service and the Unix socket are real; only the daemon is fake. It holds
//! its answer to the mark for a while and records when each line arrived. So is this Mac's pairing
//! store, the app's acpmux ([`Store`]).

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use bytes::Bytes;
use cmux_mobile_host::config::{AcpmuxTarget, ChiefSocket, ServiceConfig};
use cmux_mobile_host::lane_mark::ACPMUX_PROBE_ID;
use cmux_mobile_host::pairing::LinkAuth;
use cmux_mobile_host::services::{Peer, REMOTE_MARK_ID, serve};
use cmux_mobile_link::{Channel, ChannelEvent, Link, LinkConfig, Role};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::time::Instant;

const MARK_HELD: Duration = Duration::from_millis(300);

/// One accepted connection's lines, in order, each with when it arrived, and when the answers to
/// hostd's acpmux probe and mark went out.
#[derive(Default)]
struct Connection {
    lines: Vec<(Value, Instant)>,
    probe_answered: Option<Instant>,
    mark_answered: Option<Instant>,
}

type Seen = Arc<Mutex<Vec<Arc<Mutex<Connection>>>>>;

/// The event the fake daemon writes in the same write as the mark's answer: it must reach the
/// phone, so nothing hostd's reader buffered past the answer is lost.
const AFTER_MARK_EVENT: &str = "t45-after-mark";

/// The acpmux a fake daemon dials: its answer's `data` to hostd's probe (`acpmux_socket`, `null`
/// without one, nothing from an owner older than the check) and, on a lane marked the phone's,
/// the reason that acpmux refuses the phone's agent start with (`device.pending` where it has no
/// record of the phone, Full access off or a removed phone where it has), or none: it serves the
/// phone.
#[derive(Clone, Default)]
struct Dials {
    probe: Value,
    refuses: Option<&'static str>,
}

/// A daemon that answers every request, holds the answers to hostd's acpmux probe and mark for
/// [`MARK_HELD`] each, says `dials` to the probe, and answers the mark with `ok: mark_ok`, saying
/// the phone back (`data.phone_lane`) when it `serves_lane` (one older than the lane does not).
/// An agent start on a lane marked the phone's is answered as its acpmux answers that phone
/// ([`Dials::refuses`]); on any other connection it starts. Its reader records each line as it
/// arrives, apart from the task that answers, so a line hostd sends before an answer is seen
/// before it.
fn fake_daemon(
    listener: tokio::net::UnixListener,
    mark_ok: bool,
    serves_lane: bool,
    dials: Dials,
) -> (Seen, tokio::task::JoinHandle<()>) {
    let seen: Seen = Arc::default();
    let recorded = Arc::clone(&seen);
    let task = tokio::spawn(async move {
        let mut clients = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let (stream, _) = accepted.unwrap();
                    let connection = Arc::new(Mutex::new(Connection::default()));
                    recorded.lock().unwrap().push(Arc::clone(&connection));
                    let (read, mut write) = stream.into_split();
                    let (requests_tx, mut requests_rx) = tokio::sync::mpsc::unbounded_channel::<Value>();
                    let reading = Arc::clone(&connection);
                    clients.spawn(async move {
                        let mut lines = BufReader::new(read).lines();
                        while let Ok(Some(line)) = lines.next_line().await {
                            let request: Value = serde_json::from_str(&line).unwrap();
                            reading.lock().unwrap().lines.push((request.clone(), Instant::now()));
                            if requests_tx.send(request).is_err() {
                                return;
                            }
                        }
                    });
                    let dials = dials.clone();
                    clients.spawn(async move {
                        let mut marked = false;
                        while let Some(request) = requests_rx.recv().await {
                            let mut answer = json!({"id": request["id"], "ok": true, "data": request});
                            let mut out = String::new();
                            if request["id"] == ACPMUX_PROBE_ID {
                                tokio::time::sleep(MARK_HELD).await;
                                answer["data"] = dials.probe.clone();
                                connection.lock().unwrap().probe_answered = Some(Instant::now());
                            }
                            if request["id"] == REMOTE_MARK_ID {
                                tokio::time::sleep(MARK_HELD).await;
                                marked = request["device_id"].is_string();
                                answer["ok"] = json!(mark_ok);
                                answer["data"] = match serves_lane {
                                    true => json!({"phone_lane": request["device_id"]}),
                                    false => json!({}),
                                };
                                connection.lock().unwrap().mark_answered = Some(Instant::now());
                                out = format!("{answer}\n{}\n", json!({"event": AFTER_MARK_EVENT}));
                            }
                            match request["cmd"].as_str() {
                                Some("agent-session-start" | "mobile-chat-send") if marked => {
                                    if let Some(reason) = dials.refuses {
                                        answer = json!({"id": request["id"], "ok": false,
                                            "error_code": "not_trusted", "data": {"reason": reason}});
                                    }
                                }
                                Some("list-workspaces") => answer["data"] = json!({"registry_id": "t45", "workspaces": []}),
                                Some("list-personal") => answer["data"] = json!({"groups": [], "workspaces": []}),
                                _ if request["operation"] == "sidebar_layout.get" => answer["result"] = json!({"sections": []}),
                                _ => {}
                            }
                            if out.is_empty() {
                                out = format!("{answer}\n");
                            }
                            if write.write_all(out.as_bytes()).await.is_err() {
                                return;
                            }
                        }
                    });
                }
                _ = clients.join_next(), if !clients.is_empty() => {}
            }
        }
    });
    (seen, task)
}

/// This phone's record in this Mac's pairing store ([`Store`]).
#[derive(Clone, Copy, PartialEq, Debug)]
enum Phone {
    /// Its live record, Full access on.
    On,
    /// Its live record, Full access off.
    Off,
    /// Its record revoked: the person removed the phone.
    Removed,
    /// Its live record without the Full-access setting (an acpmux older still).
    Unsaid,
    /// No record of it yet.
    Unpaired,
    /// No acpmux answers on the app's socket.
    Unanswered,
    /// The app's acpmux takes the connection and the request, and never answers.
    Hung,
}

/// This Mac's pairing store as the app's acpmux serves it on its unix socket: every
/// `_acpmux/pair_list` is answered with the records of [`Store::set`]'s phone now, beside another
/// phone's, and counted.
#[derive(Clone, Default)]
struct Store {
    devices: Arc<Mutex<Value>>,
    reads: Arc<AtomicUsize>,
}

impl Store {
    fn set(&self, phone: Phone) {
        let record = |revoked_at: Value, full_access: bool| {
            let name = "phone-t45-phone";
            json!({"name": name, "role": "phone", "revoked_at": revoked_at, "full_access": full_access})
        };
        let other = json!({"name": "phone-other", "role": "phone", "revoked_at": null, "full_access": true});
        *self.devices.lock().unwrap() = match phone {
            Phone::On => json!([other, record(Value::Null, true)]),
            Phone::Off => json!([other, record(Value::Null, false)]),
            Phone::Removed => json!([other, record(json!("2026-12-08T00:00:00Z"), true)]),
            Phone::Unsaid => json!([other, {"name": "phone-t45-phone", "role": "phone", "revoked_at": null}]),
            Phone::Unpaired | Phone::Unanswered => json!([other]),
            Phone::Hung => Value::Null,
        };
    }

    fn reads(&self) -> usize {
        self.reads.load(Ordering::SeqCst)
    }

    /// Serves the store on `path` (nothing there for [`Phone::Unanswered`]; for [`Phone::Hung`] it
    /// reads and counts each request and answers none).
    fn serve(&self, path: &std::path::Path, phone: Phone) -> Option<tokio::task::JoinHandle<()>> {
        self.set(phone);
        if phone == Phone::Unanswered {
            return None;
        }
        let listener = tokio::net::UnixListener::bind(path).unwrap();
        let store = self.clone();
        Some(tokio::spawn(async move {
            let mut clients = tokio::task::JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => {
                        let (stream, _) = accepted.unwrap();
                        let store = store.clone();
                        clients.spawn(async move {
                            let (read, mut write) = stream.into_split();
                            let mut lines = BufReader::new(read).lines();
                            while let Ok(Some(line)) = lines.next_line().await {
                                let request: Value = serde_json::from_str(&line).unwrap();
                                if request["method"] != "_acpmux/pair_list" {
                                    continue;
                                }
                                store.reads.fetch_add(1, Ordering::SeqCst);
                                let devices = store.devices.lock().unwrap().clone();
                                if devices.is_null() {
                                    continue;
                                }
                                let result = json!({"tickets": [], "devices": devices});
                                let answer = json!({"jsonrpc": "2.0", "id": request["id"], "result": result});
                                if write.write_all(format!("{answer}\n").as_bytes()).await.is_err() {
                                    return;
                                }
                            }
                        });
                    }
                    _ = clients.join_next(), if !clients.is_empty() => {}
                }
            }
        }))
    }
}

struct Host {
    phone: Link,
    host: tokio::task::JoinHandle<()>,
    daemon: tokio::task::JoinHandle<()>,
    chief: tokio::task::JoinHandle<()>,
    seen: Seen,
    chief_seen: Seen,
    store: Store,
    store_task: Option<tokio::task::JoinHandle<()>>,
    _sockets: tempfile::TempDir,
}

/// The acpmux the Chief's owner dials for a phone's agent verbs, the app's own one being
/// `<home>/.acpmux/acpmux.sock` (NIGHTLY's) or `<home>/.acpmux/builds/<key>/acpmux.sock` (any
/// other build's, [`ChiefAcpmux::BuildHome`]).
#[derive(Clone, Copy, PartialEq, Debug)]
enum ChiefAcpmux {
    /// The app's, NIGHTLY's shared home, which the owner names through a link to the home.
    Shared,
    /// The app's, a STABLE or DEV build's own home.
    BuildHome,
    /// Another acpmux than the app's (an `ACPMUX_HOME` the app runs with): no phone records.
    Other,
    /// An owner older than the check, and so than the lane: it says nothing of its acpmux.
    Unreported,
    /// An owner with no acpmux (`null`).
    NoAcpmux,
    /// An app that names no acpmux: hostd never marks the Chief lane, as before T45.
    Unnamed,
}

async fn host(mark_ok: bool) -> Host {
    host_with(mark_ok, true, ChiefAcpmux::Shared, None, Phone::On).await
}

/// [`host`], its daemons serving a phone's lane or older than it (`serves_lane`), the Chief's
/// owner dialing `acpmux` with `refuses` its answer to the phone there ([`Dials::refuses`]), and
/// the app's acpmux holding `phone`'s record ([`Store`]).
async fn host_with(
    mark_ok: bool,
    serves_lane: bool,
    acpmux: ChiefAcpmux,
    refuses: Option<&'static str>,
    phone: Phone,
) -> Host {
    let sockets = tempfile::tempdir().unwrap();
    let listener = tokio::net::UnixListener::bind(sockets.path().join("main.sock")).unwrap();
    let (seen, daemon) = fake_daemon(listener, mark_ok, serves_lane, Dials::default());
    // The Chief's owner is a daemon of its own, on its own socket (`daemon` refuses that path).
    let chief_socket = sockets.path().join("chief").join("owner.sock");
    std::fs::create_dir_all(chief_socket.parent().unwrap()).unwrap();
    let chief_listener = tokio::net::UnixListener::bind(&chief_socket).unwrap();
    let home = sockets.path().join("home");
    std::fs::create_dir_all(home.join(".acpmux/builds/key")).unwrap();
    std::os::unix::fs::symlink(&home, sockets.path().join("linked-home")).unwrap();
    let (shared, own) = (home.join(".acpmux/acpmux.sock"), home.join(".acpmux/builds/key/acpmux.sock"));
    let linked = sockets.path().join("linked-home/.acpmux/acpmux.sock");
    let (app, probe) = match acpmux {
        ChiefAcpmux::Shared => (Some(shared), json!({"acpmux_socket": linked})),
        ChiefAcpmux::BuildHome => (Some(own.clone()), json!({"acpmux_socket": own})),
        ChiefAcpmux::Other => (Some(shared), json!({"acpmux_socket": own})),
        ChiefAcpmux::Unreported => (Some(shared), json!({})),
        ChiefAcpmux::NoAcpmux => (Some(shared), json!({"acpmux_socket": null})),
        ChiefAcpmux::Unnamed => (None, json!({"acpmux_socket": shared})),
    };
    let dials = Dials { probe, refuses };
    let (chief_seen, chief) = fake_daemon(chief_listener, mark_ok, serves_lane, dials);
    let store = Store::default();
    let store_task = app.as_deref().and_then(|app| store.serve(app, phone));
    let config = Arc::new(ServiceConfig {
        tui_socket_dir: sockets.path().to_owned(),
        default_session: "main".into(),
        default_socket: None,
        file_roots: vec![],
        acpmux: AcpmuxTarget::Fixed { url: "ws://127.0.0.1:1/".into(), token: None },
        pairing: None,
        agent_tab_host: None,
        uploads_dir: sockets.path().join("uploads"),
        chief_socket: Some(ChiefSocket { path: chief_socket, app_acpmux: app }),
        browser: cmux_mobile_host::browser::BrowserConfig::new(None, 1),
        surface: cmux_mobile_host::surface::SurfaceConfig::new(None, 1),
    });
    let (phone_stream, mac_stream) = tokio::io::duplex(64 * 1024);
    let phone = Link::new(phone_stream, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(mac_stream, Role::Mac, LinkConfig::default(), None);
    let host = tokio::spawn(async move {
        while let Some(incoming) = mac.accept().await {
            serve(
                Arc::clone(&config),
                Peer {
                    device_id: "t45-phone".into(),
                    session_id: "t45-session".into(),
                    video: None,
                    session_exposure: None,
                },
                Arc::new(LinkAuth::default()),
                incoming,
            )
            .await;
        }
    });
    Host { phone, host, daemon, chief, seen, chief_seen, store, store_task, _sockets: sockets }
}

/// The connection of `seen` that carried the phone's request `id`.
fn carried(seen: &Seen, id: &str) -> Option<Arc<Mutex<Connection>>> {
    seen.lock()
        .unwrap()
        .iter()
        .find(|connection| connection.lock().unwrap().lines.iter().any(|(line, _)| line["id"] == id))
        .cloned()
}

impl Host {
    /// The daemon connection that carried the phone's request `id`.
    fn connection_with(&self, id: &str) -> Option<Arc<Mutex<Connection>>> {
        carried(&self.seen, id)
    }

    /// The Chief owner's connection that carried the phone's request `id`.
    fn chief_connection_with(&self, id: &str) -> Option<Arc<Mutex<Connection>>> {
        carried(&self.chief_seen, id)
    }

    async fn stop(self) {
        self.phone.close("test complete");
        self.host.abort();
        self.daemon.abort();
        self.chief.abort();
        if let Some(store) = &self.store_task {
            store.abort();
        }
        let _ = self.host.await;
        let _ = self.daemon.await;
        let _ = self.chief.await;
    }
}

async fn next_event(channel: &mut Channel) -> Option<ChannelEvent> {
    tokio::time::timeout(Duration::from_secs(15), channel.recv()).await.expect("in time")
}

/// The phone's first line goes out with the channel; hostd's mark reaches the daemon first, with
/// `remote: true` and the link's device id, and the phone's line follows only once the daemon
/// answered the mark. The phone never sees the mark's answer, and it gets what the daemon wrote
/// right behind that answer.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_mark_reaches_the_daemon_and_is_answered_before_the_phones_first_line() {
    let host = host(true).await;
    let mut channel = host.phone.open("daemon", json!({})).await.unwrap();
    channel.send(Bytes::from_static(b"{\"id\":\"p1\",\"cmd\":\"identify\"}\n")).await.unwrap();
    let mut buffer = Vec::new();
    let mut received = Vec::new();
    while !(received.iter().any(|line: &Value| line["id"] == "p1")
        && received.iter().any(|line: &Value| line["event"] == AFTER_MARK_EVENT))
    {
        if let Some(end) = buffer.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = buffer.drain(..=end).collect();
            received.push(serde_json::from_slice::<Value>(&line).unwrap());
            continue;
        }
        match next_event(&mut channel).await {
            Some(ChannelEvent::Data(data)) => buffer.extend_from_slice(&data),
            other => panic!(
                "the daemon channel ended before the phone's answer and the event: {other:?} {received:?}"
            ),
        }
    }
    assert!(
        received.iter().all(|line| line["id"] != REMOTE_MARK_ID),
        "the mark's answer reached the phone: {received:?}"
    );

    let connection = host.connection_with("p1").expect("the phone's line reached the daemon");
    let (lines, answered) = {
        let connection = connection.lock().unwrap();
        (connection.lines.clone(), connection.mark_answered)
    };
    assert_eq!(
        lines[0].0,
        json!({"cmd": "set-client-info", "id": REMOTE_MARK_ID, "remote": true, "device_id": "t45-phone",
            "capabilities": ["phone-lane-v1"]}),
        "the connection's first line is hostd's remote mark, a phone's lane"
    );
    let (_, phone_arrived) = lines.iter().find(|(line, _)| line["id"] == "p1").unwrap();
    let answered = answered.expect("the mark was answered");
    assert!(*phone_arrived >= answered, "the phone's line reached the daemon before the mark was answered");
    channel.close("eof", "").await;
    host.stop().await;
}

/// A daemon that refuses the mark gets no phone line: the channel closes `unavailable`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_refused_mark_closes_the_channel_before_any_phone_line() {
    let host = host(false).await;
    let mut channel = host.phone.open("daemon", json!({})).await.unwrap();
    channel.send(Bytes::from_static(b"{\"id\":\"p1\",\"cmd\":\"identify\"}\n")).await.unwrap();
    let code = match next_event(&mut channel).await {
        Some(ChannelEvent::Data(data)) => {
            panic!("the phone got a daemon line: {}", String::from_utf8_lossy(&data))
        }
        Some(ChannelEvent::Closed(info)) => info.code,
        None => "none".into(),
    };
    assert_eq!(code, "unavailable");
    assert!(host.connection_with("p1").is_none(), "the phone's line reached a daemon that refused the mark");
    host.stop().await;
}

/// T45: a phone's Chief lane is marked that phone's lane (its device id and `phone-lane-v1`,
/// without `remote`) before the phone's first line, so the Chief's owner names the phone on each
/// link it opens to acpmux for the lane's agent verbs, as the daemon lane does. hostd first asks
/// the owner which acpmux it dials: the phone's line, sent while that probe waits, waits too, for
/// the probe's answer and then the mark's, and never reaches the owner unmarked.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_chief_lanes_probe_and_mark_both_come_before_its_first_line() {
    let host = host(true).await;
    let mut channel = host.phone.open("chief", json!({})).await.unwrap();
    channel.send(Bytes::from_static(b"{\"id\":\"c1\",\"cmd\":\"conversation-list\"}\n")).await.unwrap();
    let received = answers(&mut channel, &["c1"]).await;
    assert!(received.keys().all(|id| id == "c1"), "{received:?}");
    let connection = host.chief_connection_with("c1").expect("the phone's line reached the Chief's owner");
    let (timed, probed, marked) = {
        let connection = connection.lock().unwrap();
        (connection.lines.clone(), connection.probe_answered, connection.mark_answered)
    };
    let lines: Vec<&Value> = timed.iter().map(|(line, _)| line).collect();
    assert_eq!(
        lines[..2],
        [
            &json!({"cmd": "set-client-info", "id": ACPMUX_PROBE_ID}),
            &json!({"cmd": "set-client-info", "id": REMOTE_MARK_ID, "device_id": "t45-phone",
                "capabilities": ["phone-lane-v1"]}),
        ],
        "the connection's first lines are hostd's probe and its mark of the phone's lane"
    );
    let (_, phone_arrived) = timed.iter().find(|(line, _)| line["id"] == "c1").unwrap();
    let (probed, marked) = (probed.expect("the probe was answered"), marked.expect("the mark was answered"));
    assert!(probed <= marked && marked <= *phone_arrived, "the phone's line came before the mark's answer");
    channel.close("eof", "").await;
    host.stop().await;
}

/// Reads the channel's daemon lines until each of `ids` was answered: the answers by id.
async fn answers(channel: &mut Channel, ids: &[&str]) -> std::collections::HashMap<String, Value> {
    let mut buffer = Vec::new();
    let mut answered = std::collections::HashMap::new();
    while !ids.iter().all(|id| answered.contains_key(*id)) {
        if let Some(end) = buffer.iter().position(|&b| b == b'\n') {
            let line: Vec<u8> = buffer.drain(..=end).collect();
            let line: Value = serde_json::from_slice(&line).unwrap();
            if let Some(id) = line["id"].as_str() {
                answered.insert(id.to_owned(), line);
            }
            continue;
        }
        match next_event(channel).await {
            Some(ChannelEvent::Data(data)) => buffer.extend_from_slice(&data),
            other => panic!("the channel ended before {ids:?} were answered: {other:?} {answered:?}"),
        }
    }
    answered
}

/// T45: a daemon older than the phone's lane drops `phone-lane-v1` and does not say the phone back,
/// so its links for the lane's agent verbs would be its own, the Mac app's. hostd refuses those
/// verbs itself, and they never reach that daemon; the rest of the lane (here `conversation-list`)
/// goes on. A daemon that says the phone back gets them. hostd ships with the app, so an older
/// daemon is the app's update still handing over: `daemon.updating`, retryable, which the phone
/// retries quietly, never "Update cmux" on a Mac already updated. A Chief owner that does not say
/// the phone back may stay older (one another install started is never handed over): hostd judges
/// its lane by the phone's record instead, here Full access off (`chief.owner_outdated`).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_daemon_older_than_the_lane_gets_none_of_its_agent_verbs() {
    for (serves_lane, service) in [(false, "daemon"), (false, "chief"), (true, "daemon"), (true, "chief")] {
        let host = host_with(true, serves_lane, ChiefAcpmux::Shared, None, Phone::Off).await;
        let mut channel = host.phone.open(service, json!({})).await.unwrap();
        let lines = b"{\"id\":\"a1\",\"cmd\":\"agent-session-start\",\"surface\":3}\n{\"id\":\"p1\",\"cmd\":\"conversation-list\"}\n";
        channel.send(Bytes::from_static(lines)).await.unwrap();
        let answered = answers(&mut channel, &["a1", "p1"]).await;
        let carried = |id| match service {
            "chief" => host.chief_connection_with(id),
            _ => host.connection_with(id),
        };
        assert!(carried("p1").is_some(), "{service}: the rest of the lane goes on");
        if serves_lane {
            assert!(carried("a1").is_some(), "{service}: a daemon that serves the lane gets the start");
            assert_eq!(answered["a1"]["ok"], json!(true), "{service}: {}", answered["a1"]);
        } else {
            assert!(carried("a1").is_none(), "{service}: the start reached a daemon older than the lane");
            assert_eq!(answered["a1"]["ok"], json!(false), "{service}: {}", answered["a1"]);
            let (reason, retryable) = match service {
                "chief" => ("chief.owner_outdated", Value::Null),
                _ => ("daemon.updating", json!(true)),
            };
            assert_eq!(answered["a1"]["data"]["reason"], json!(reason), "{service}");
            assert_eq!(answered["a1"]["data"]["retryable"], retryable, "{service}");
            if service == "daemon" {
                let copy = "cmux on this Mac is finishing an update; try again in a moment";
                assert_eq!(answered["a1"]["error"], json!(copy), "{service}");
            }
        }
        channel.close("eof", "").await;
        host.stop().await;
    }
}

/// The phone's agent start, mobile chat send and conversation list on its Chief lane.
const CHIEF_LINES: &[u8] = b"{\"id\":\"a1\",\"cmd\":\"agent-session-start\",\"surface\":3}\n\
{\"id\":\"m1\",\"cmd\":\"mobile-chat-send\",\"session_id\":\"s\",\"text\":\"hi\"}\n\
{\"id\":\"p1\",\"cmd\":\"conversation-list\"}\n";

/// The Chief owner's answers to [`CHIEF_LINES`] on a host whose owner dials `acpmux`, with
/// `refuses` that acpmux's answer to the phone, and the app's acpmux holding `phone`'s record; the
/// lines the owner got, in order; and how often hostd read the store. Fails after 5 s.
async fn chief_answers(
    serves_lane: bool,
    acpmux: ChiefAcpmux,
    refuses: Option<&'static str>,
    phone: Phone,
) -> (std::collections::HashMap<String, Value>, Vec<Value>, usize) {
    let host = host_with(true, serves_lane, acpmux, refuses, phone).await;
    let mut channel = host.phone.open("chief", json!({})).await.unwrap();
    channel.send(Bytes::from_static(CHIEF_LINES)).await.unwrap();
    let answered = tokio::time::timeout(Duration::from_secs(5), answers(&mut channel, &["a1", "m1", "p1"]))
        .await
        .unwrap_or_else(|_| panic!("{acpmux:?}: the phone's lines waited past 5 s"));
    let connection = host.chief_connection_with("p1").expect("the list reached the Chief's owner");
    let lines = connection.lock().unwrap().lines.iter().map(|(line, _)| line.clone()).collect();
    let reads = host.store.reads();
    channel.close("eof", "").await;
    host.stop().await;
    (answered, lines, reads)
}

/// T45: the Chief's owner runs a phone's agent verbs on the acpmux it dials itself, its build's
/// (`~/.acpmux` for NIGHTLY, `~/.acpmux/builds/<key>` for STABLE and DEV), which is the app's,
/// where the phone's record is, whatever acpmux the Chief's brain uses. hostd marks the lane the
/// phone's there for every build, so that acpmux's answer to the phone (Full access off, the
/// phone removed) reaches it; before, only NIGHTLY's Chief lane was marked. hostd reads no store
/// for such a lane: acpmux judges it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn on_the_apps_acpmux_the_chief_lane_is_the_phones_for_every_build() {
    for acpmux in [ChiefAcpmux::Shared, ChiefAcpmux::BuildHome] {
        for reason in ["remote.cwd_outside_roots", "device.revoked"] {
            let (answered, lines, reads) = chief_answers(true, acpmux, Some(reason), Phone::Off).await;
            let hostd: Vec<&Value> = lines[..2].iter().map(|line| &line["id"]).collect();
            assert_eq!(hostd, [ACPMUX_PROBE_ID, REMOTE_MARK_ID], "{acpmux:?}: {lines:?}");
            for id in ["a1", "m1"] {
                assert_eq!(answered[id]["data"]["reason"], json!(reason), "{acpmux:?}: {}", answered[id]);
            }
            assert_eq!(answered["p1"]["ok"], json!(true), "{acpmux:?}: {}", answered["p1"]);
            assert_eq!(reads, 0, "{acpmux:?}: hostd read the store for a lane acpmux judges");
        }
    }
}

/// The reason a Chief lane's agent verb is refused with when this Mac could not confirm the
/// phone's access: no app's acpmux, none answering, or a record that does not say.
const ACCESS_UNCONFIRMED: &str = "chief.access_unconfirmed";

/// How hostd answers an agent verb on a Chief lane it judges by the phone's record, with
/// `unmarked` the reason the lane is not the phone's: `None` when the verb goes to the owner, else
/// the refusal's reason and whether it is retryable. Full access off says why the lane is not the
/// phone's; a record hostd could not read says only that.
fn judged(phone: Phone, unmarked: &'static str) -> Option<(&'static str, bool)> {
    match phone {
        Phone::On => None,
        Phone::Removed => Some(("device.revoked", false)),
        Phone::Unpaired => Some(("device.pending", true)),
        Phone::Off => Some((unmarked, false)),
        Phone::Unsaid | Phone::Unanswered | Phone::Hung => Some((ACCESS_UNCONFIRMED, false)),
    }
}

/// [`chief_answers`] for each record the phone may have, on a lane hostd does not mark the phone's
/// (an owner dialing `acpmux`): the owner never gets the mark, the phone's conversation list goes
/// on, and its agent start and mobile chat send reach the owner only as [`judged`] says, by the
/// phone's record read from the app's acpmux (none when nothing answers there). Every case is run
/// and each wrong one said.
async fn judged_by_the_store(acpmux: ChiefAcpmux, serves_lane: bool, unmarked: &'static str) {
    let mut wrong = Vec::new();
    for phone in [Phone::Off, Phone::Removed, Phone::Unpaired, Phone::Unsaid, Phone::Unanswered, Phone::On] {
        let (answered, lines, reads) = chief_answers(serves_lane, acpmux, None, phone).await;
        let outcome = |id: &str| {
            let answer = &answered[id];
            let reason = answer["data"]["reason"].as_str().unwrap_or("none").to_owned();
            (answer["ok"] != true).then(|| (reason, answer["data"]["retryable"].as_bool().unwrap_or(false)))
        };
        let expected = judged(phone, unmarked).map(|(reason, retryable)| (reason.to_owned(), retryable));
        let owner: Vec<&str> = lines.iter().map(|line| line["id"].as_str().unwrap_or("none")).collect();
        let reached = if expected.is_none() {
            vec![ACPMUX_PROBE_ID, "a1", "m1", "p1"]
        } else {
            vec![ACPMUX_PROBE_ID, "p1"]
        };
        let seen = (outcome("a1"), outcome("m1"), outcome("p1"), owner, reads > 0);
        let want = (expected.clone(), expected, None, reached, phone != Phone::Unanswered);
        if seen != want {
            wrong.push(format!(
                "{acpmux:?}, {phone:?}: (a1, m1, p1, owner's lines, store read) {seen:?}, want {want:?}"
            ));
        }
    }
    assert!(wrong.is_empty(), "\n{}", wrong.join("\n"));
}

/// T45: an owner that dials another acpmux than the app's (an `ACPMUX_HOME` the app runs with, a
/// DEV build attached to another acpmux, builds that share one Chief home), or none (`null`), has
/// no record of the phone there, so hostd cannot mark the lane the phone's; unmarked, the owner
/// would run the phone's agent verbs on its own links, as the Mac app, whatever the phone's Full
/// access says. hostd judges each by the phone's record in the app's pairing store instead: Full
/// access on, it goes on as the person; off, refused (`chief.separate_agent_service`, not
/// retryable); a record without the setting, or no store answering, refused as unconfirmed
/// (`chief.access_unconfirmed`, not retryable); a removed phone `device.revoked`; one with no
/// record yet `device.pending`, retryable.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_owner_on_another_acpmux_serves_the_chief_lane_by_the_phones_record() {
    for acpmux in [ChiefAcpmux::Other, ChiefAcpmux::NoAcpmux] {
        judged_by_the_store(acpmux, true, "chief.separate_agent_service").await;
    }
}

/// T45: an owner that says nothing of its acpmux is older than the check, and so than the lane
/// (both came at once), and may stay so: an owner another install started (one sharing NIGHTLY's
/// Chief home after a reboot) is never handed over. It dials its own build's acpmux and would run
/// the phone's agent verbs there by the Mac app's rights: hostd judges them by the phone's record,
/// refusing them unless Full access is on (`chief.owner_outdated`, not retryable: nothing says it
/// passes).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_owner_older_than_the_check_serves_the_chief_lane_by_the_phones_record() {
    judged_by_the_store(ChiefAcpmux::Unreported, false, "chief.owner_outdated").await;
}

/// T45: an app that names no acpmux to hostd leaves it no pairing store to read: the phone's agent
/// verbs on its Chief lane are refused as unconfirmed (`chief.access_unconfirmed`, not retryable),
/// whatever its owner dials, and never reach the owner; the rest of the lane goes on.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn without_the_apps_acpmux_the_chief_lanes_agent_verbs_are_refused() {
    let (answered, lines, _) = chief_answers(true, ChiefAcpmux::Unnamed, None, Phone::On).await;
    for id in ["a1", "m1"] {
        assert_eq!(answered[id]["ok"], json!(false), "{}", answered[id]);
        assert_eq!(answered[id]["data"]["reason"], json!(ACCESS_UNCONFIRMED), "{}", answered[id]);
        assert_eq!(
            answered[id]["error"],
            json!(
                "cmux on this Mac couldn't confirm this phone's access; open cmux on the Mac, then try again"
            ),
            "{}",
            answered[id]
        );
        assert_eq!(answered[id]["data"]["retryable"], Value::Null, "{}", answered[id]);
    }
    assert_eq!(answered["p1"]["ok"], json!(true), "{}", answered["p1"]);
    let ids: Vec<&Value> = lines.iter().map(|line| &line["id"]).collect();
    assert_eq!(ids, [ACPMUX_PROBE_ID, "p1"], "{lines:?}");
}

/// T45: an app's acpmux that takes hostd's connection and its `_acpmux/pair_list` and never
/// answers fails closed: once hostd's wait for the store ends (3 s), the phone's agent verbs on a
/// Chief lane it judges are refused as unconfirmed (`chief.access_unconfirmed`, not retryable) and
/// never reach the owner, and the phone's conversation list on the same lane goes on. Without that
/// wait the lane would hang behind the first agent verb.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_store_that_never_answers_refuses_the_chief_lanes_agent_verbs() {
    let started = Instant::now();
    let (answered, lines, reads) = chief_answers(true, ChiefAcpmux::Other, None, Phone::Hung).await;
    let waited = started.elapsed();
    for id in ["a1", "m1"] {
        let answer = &answered[id];
        assert_eq!(answer["ok"], json!(false), "{answer}");
        assert_eq!(answer["data"]["reason"], json!(ACCESS_UNCONFIRMED), "{answer}");
        assert_eq!(answer["data"]["retryable"], Value::Null, "{answer}");
    }
    assert_eq!(answered["p1"]["ok"], json!(true), "{}", answered["p1"]);
    let ids: Vec<&Value> = lines.iter().map(|line| &line["id"]).collect();
    assert_eq!(ids, [ACPMUX_PROBE_ID, "p1"], "{lines:?}");
    assert!(reads > 0, "the store never got hostd's list request");
    assert!(waited >= Duration::from_secs(3), "the lane did not wait for the store: {waited:?}");
}

/// The phone's mobile chat send `id` on `channel`, and its answer.
async fn chat_send(channel: &mut Channel, id: &str) -> Value {
    let line = json!({"id": id, "cmd": "mobile-chat-send", "session_id": "s", "text": "hi"});
    channel.send(Bytes::from(format!("{line}\n"))).await.unwrap();
    answers(channel, &[id]).await.remove(id).unwrap()
}

/// T45: the person's Full access switch reaches an open Chief lane hostd judges: once its read of
/// the store is older than a second, the next agent verb after a switch off is refused, and the
/// next after a switch on goes on.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_full_access_switch_reaches_the_next_agent_verb_on_a_judged_chief_lane() {
    let host = host_with(true, true, ChiefAcpmux::Other, None, Phone::On).await;
    let mut channel = host.phone.open("chief", json!({})).await.unwrap();
    let answer = chat_send(&mut channel, "m1").await;
    assert_eq!(answer["ok"], json!(true), "Full access on: {answer}");
    host.store.set(Phone::Off);
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let answer = chat_send(&mut channel, "m2").await;
    assert_eq!(answer["ok"], json!(false), "Full access off: {answer}");
    assert_eq!(answer["data"]["reason"], json!("chief.separate_agent_service"), "{answer}");
    host.store.set(Phone::On);
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let answer = chat_send(&mut channel, "m3").await;
    assert_eq!(answer["ok"], json!(true), "Full access on again: {answer}");
    assert!(host.chief_connection_with("m2").is_none(), "the send made while off reached the owner");
    assert!(host.chief_connection_with("m3").is_some());
    channel.close("eof", "").await;
    host.stop().await;
}
