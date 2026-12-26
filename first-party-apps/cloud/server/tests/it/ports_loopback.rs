//! The real tunnel (`loopback-forward-v1` on the link socket) against a fake
//! machine daemon on a Unix socket in a temp folder (no network listener).

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use cmux_cloud::link::Carrier;
use cmux_cloud::ports::{Edge, LoopbackTunnel, PortTunnel, TunnelConn, TunnelError};
use cmux_cloud::{Request, Server};
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, TcpStream};
use std::os::unix::net::UnixListener;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::attach_common::{FakeSpawner, FakeTransport, ManualClock, attach};
use crate::common::FakeControlPlane;
use crate::edge_common::FakeTransfer;
use crate::serve_common::Host;

fn socket_path(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("cxl-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir.join("s")
}

fn carrier(socket: PathBuf) -> Carrier {
    Carrier {
        id: "cloud-vm/vm_alpha01#1".into(),
        target: "vm_alpha01".into(),
        generation: 1,
        socket,
    }
}

/// Queues one line for the daemon's writer thread.
fn send(out: &std::sync::mpsc::Sender<Value>, value: Value) {
    let _ = out.send(value);
}

/// A daemon that answers the handshake, then echoes every data frame back
/// (with credit) and logs every command it got. Like the real daemon, it
/// reads and writes on separate threads, so a full socket in one direction
/// never stops the other.
fn fake_daemon(path: &PathBuf, capable: bool) -> Arc<Mutex<Vec<Value>>> {
    let listener = UnixListener::bind(path).unwrap();
    let log = Arc::new(Mutex::new(Vec::new()));
    let seen = Arc::clone(&log);
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut socket = stream.try_clone().unwrap();
        let (out, lines) = std::sync::mpsc::channel::<Value>();
        std::thread::spawn(move || {
            for value in lines {
                let mut line = value.to_string();
                line.push('\n');
                if socket.write_all(line.as_bytes()).is_err() {
                    break;
                }
            }
        });
        for line in BufReader::new(stream).lines() {
            let Ok(line) = line else { break };
            let message: Value = serde_json::from_str(&line).unwrap();
            seen.lock().unwrap().push(message.clone());
            let id = message["id"].clone();
            match message["cmd"].as_str().unwrap_or_default() {
                "identify" => {
                    let caps = if capable { json!(["loopback-forward-v1"]) } else { json!([]) };
                    send(
                        &out,
                        json!({"id": id, "ok": true, "data": {"app": "cmux-tui", "capabilities": caps}}),
                    );
                }
                "set-client-info" => send(&out, json!({"id": id, "ok": true, "data": {}})),
                "loopback-open" => {
                    if message["port"] == 22 {
                        send(
                            &out,
                            json!({"id": id, "ok": false, "error": "port denied",
                            "error_code": "loopback.denied-port"}),
                        );
                    } else {
                        send(
                            &out,
                            json!({"id": id, "ok": true,
                            "data": {"stream": 1, "address": "127.0.0.1:3000", "window": 262_144}}),
                        );
                    }
                }
                "loopback-data" => {
                    let bytes = STANDARD.decode(message["data"].as_str().unwrap()).unwrap();
                    send(
                        &out,
                        json!({"event": "loopback-credit", "stream": 1, "bytes": bytes.len()}),
                    );
                    send(
                        &out,
                        json!({"event": "loopback-data", "stream": 1, "data": STANDARD.encode(bytes)}),
                    );
                }
                "loopback-shutdown" => {
                    send(&out, json!({"event": "loopback-eof", "stream": 1}));
                    send(&out, json!({"event": "loopback-closed", "stream": 1}));
                }
                _ => {}
            }
        }
    });
    log
}

#[test]
fn the_real_tunnel_handshakes_and_carries_bytes_with_credit() {
    let path = socket_path("ok");
    let log = fake_daemon(&path, true);
    let conn = LoopbackTunnel.open(&carrier(path), "localhost", 3000).unwrap();
    let (mut reader, mut writer) = (conn.reader, conn.writer);
    let payload: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    let sent = payload.clone();
    let up = std::thread::spawn(move || {
        writer.write_all(&sent).unwrap();
        writer.shutdown_write().unwrap();
    });
    let mut back = Vec::new();
    reader.read_to_end(&mut back).unwrap();
    up.join().unwrap();
    assert_eq!(back, payload);
    let log = log.lock().unwrap().clone();
    let commands: Vec<String> =
        log.iter().filter_map(|m| m["cmd"].as_str().map(str::to_owned)).collect();
    assert_eq!(&commands[..3], ["identify", "set-client-info", "loopback-open"]);
    assert_eq!(log[1]["capabilities"], json!(["loopback-forward-v1"]));
    let open = &log[2];
    assert_eq!((open["host"].as_str(), open["port"].as_u64()), (Some("localhost"), Some(3000)));
    assert!(commands.contains(&"loopback-credit".to_owned()), "the client grants credit back");
    let shutdown = commands.iter().position(|c| c == "loopback-shutdown").expect("half close");
    let last_data = commands.iter().rposition(|c| c == "loopback-data").expect("data");
    assert!(last_data < shutdown, "the half close follows every data frame");
}

#[test]
fn a_machine_without_the_capability_or_a_refused_port_is_a_typed_error() {
    let path = socket_path("old");
    fake_daemon(&path, false);
    assert!(matches!(
        LoopbackTunnel.open(&carrier(path), "localhost", 3000),
        Err(TunnelError::Unsupported(_))
    ));
    let path = socket_path("deny");
    fake_daemon(&path, true);
    match LoopbackTunnel.open(&carrier(path), "localhost", 22) {
        Err(TunnelError::Refused { code, .. }) => assert_eq!(code, "loopback.denied-port"),
        other => panic!("expected a refusal, got {:?}", other.err()),
    }
    let gone = socket_path("gone");
    assert!(matches!(
        LoopbackTunnel.open(&carrier(gone), "localhost", 3000),
        Err(TunnelError::Down(_))
    ));
}

/// What the machine on the link's socket answers.
#[derive(Clone, Copy, PartialEq)]
enum Machine {
    /// A Cloud machine's owner link today: `identify` lists no loopback forwarding, and the
    /// command is refused by its name.
    TakesNoStreams,
    /// The same link if it listed the capability but still refused the command.
    ListsButRefuses,
    /// It would carry streams; nothing listens on the port.
    NothingListens,
    /// It carries streams, and the port echoes.
    Echoes,
}

/// A machine that answers every connection to its socket, each as `now` says at that moment.
fn machine(path: &PathBuf, first: Machine) -> Arc<Mutex<Machine>> {
    let listener = UnixListener::bind(path).unwrap();
    let now = Arc::new(Mutex::new(first));
    let mode = Arc::clone(&now);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let (Ok(stream), mode) = (stream, Arc::clone(&mode)) else { break };
            std::thread::spawn(move || {
                let mut out = stream.try_clone().unwrap();
                for line in BufReader::new(stream).lines() {
                    let Ok(line) = line else { break };
                    let message: Value = serde_json::from_str(&line).unwrap();
                    let (id, mode) = (message["id"].clone(), *mode.lock().unwrap());
                    let refused = |code: &str| json!({"id": id, "ok": false, "error": code, "error_code": code});
                    let answers = match message["cmd"].as_str().unwrap_or_default() {
                        "identify" if mode == Machine::TakesNoStreams => {
                            vec![
                                json!({"id": id, "ok": true, "data": {"capabilities": ["attach-identity-v1"]}}),
                            ]
                        }
                        "identify" => {
                            vec![
                                json!({"id": id, "ok": true, "data": {"capabilities": ["loopback-forward-v1"]}}),
                            ]
                        }
                        "set-client-info" => vec![json!({"id": id, "ok": true, "data": {}})],
                        "loopback-open" => vec![match mode {
                            Machine::TakesNoStreams | Machine::ListsButRefuses => {
                                refused("remote_denied")
                            }
                            Machine::NothingListens => refused("loopback.refused"),
                            Machine::Echoes => {
                                json!({"id": id, "ok": true, "data": {"stream": 1, "window": 262_144}})
                            }
                        }],
                        "loopback-data" => {
                            vec![
                                json!({"event": "loopback-data", "stream": 1, "data": message["data"]}),
                            ]
                        }
                        _ => Vec::new(),
                    };
                    for answer in answers {
                        if out.write_all(format!("{answer}\n").as_bytes()).is_err() {
                            return;
                        }
                    }
                }
            });
        }
    });
    now
}

/// The real tunnel, with the fake link's socket replaced by the machine's above.
struct RealTunnelTo(PathBuf);

impl PortTunnel for RealTunnelTo {
    fn open(&self, carrier: &Carrier, host: &str, port: u16) -> Result<TunnelConn, TunnelError> {
        let carrier = Carrier { socket: self.0.clone(), ..carrier.clone() };
        LoopbackTunnel.open(&carrier, host, port)
    }
}

fn server(socket: PathBuf) -> Server<FakeControlPlane> {
    let edge = Edge::new(Arc::new(RealTunnelTo(socket)), Box::new(FakeTransfer::default()));
    let attached = attach(&FakeSpawner::default(), &FakeTransport::default())
        .with_env(crate::attach_common::test_env());
    Server::with_parts(FakeControlPlane::with(&["vm-get"]), attached, edge)
}

fn forward(key: &str) -> Request {
    Request::new("cloud.port.forward", json!({"machine": "vm_alpha01", "port": 3000})).key(key)
}

fn listed(server: &mut Server<FakeControlPlane>) -> Value {
    server.handle(&Request::new("cloud.port.list", json!({}))).unwrap()["forwards"].clone()
}

/// What a program on this Mac gets back from the forward for `ping`.
fn ping(answer: &Value) -> Vec<u8> {
    let port = u16::try_from(answer["localPort"].as_u64().unwrap()).unwrap();
    let mut tcp = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).unwrap();
    tcp.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let _ = tcp.write_all(b"ping");
    let mut back = [0u8; 4];
    match tcp.read_exact(&mut back) {
        Ok(()) => back.to_vec(),
        Err(_) => Vec::new(),
    }
}

/// It answered `up` with an address, and every connection to that address was dropped unsaid.
#[test]
fn a_machine_that_takes_no_streams_refuses_the_forward_itself() {
    for (name, mode) in [("none", Machine::TakesNoStreams), ("denied", Machine::ListsButRefuses)] {
        let path = socket_path(name);
        machine(&path, mode);
        let mut server = server(path);
        let error = match server.handle(&forward("f-1")) {
            Ok(answer) => panic!("answered {answer}, and a connection got {:?}", ping(&answer)),
            Err(error) => error,
        };
        assert_eq!(error.code, "cmux.cloud.port_refused");
        assert!(
            error.message.contains("port 3000 of machine vm_alpha01 was not forwarded"),
            "{error:?}"
        );
        assert_eq!(listed(&mut server), json!([]), "no forward is left behind");
    }
}

/// The machine decides, not a rule on this Mac: the same call works once it takes streams.
#[test]
fn the_same_forward_works_once_the_machine_takes_streams() {
    let path = socket_path("later");
    let now = machine(&path, Machine::TakesNoStreams);
    let mut server = server(path);
    server.handle(&forward("f-1")).unwrap_err();
    *now.lock().unwrap() = Machine::Echoes;
    let answer = server.handle(&forward("f-2")).unwrap();
    assert_eq!((&answer["state"], ping(&answer)), (&json!("up"), b"ping".to_vec()), "{answer}");
}

/// A dev server may start after its forward: that is no refusal, and the list says what is missing.
#[test]
fn a_port_nothing_listens_on_yet_is_forwarded_and_says_so() {
    let path = socket_path("quiet");
    let now = machine(&path, Machine::NothingListens);
    let mut server = server(path);
    let answer = server.handle(&forward("f-1")).unwrap();
    assert_eq!(answer["state"], "up");
    assert!(answer["reason"].as_str().unwrap().contains("loopback.refused"), "{answer}");
    *now.lock().unwrap() = Machine::Echoes;
    assert_eq!(ping(&answer), b"ping");
    assert_eq!(listed(&mut server)[0]["reason"], Value::Null, "it answers now");
}

#[test]
fn a_forward_that_stops_working_is_down_in_the_list() {
    let path = socket_path("breaks");
    let now = machine(&path, Machine::Echoes);
    let mut server = server(path);
    let answer = server.handle(&forward("f-1")).unwrap();
    assert_eq!(ping(&answer), b"ping");
    *now.lock().unwrap() = Machine::ListsButRefuses;
    assert_eq!(ping(&answer), b"");
    let broken = listed(&mut server)[0].clone();
    assert_eq!(broken["state"], "down", "{broken}");
    assert!(broken["reason"].as_str().unwrap().contains("remote_denied"), "{broken}");
    assert_eq!(server.handle(&forward("f-2")).unwrap_err().code, "cmux.cloud.port_refused");
}

/// The Cloud page's server, whose machine's link takes connections and never answers one.
fn host_of_a_silent_machine(name: &str) -> (Host, ManualClock, UnixListener) {
    let path = socket_path(name);
    let silent = UnixListener::bind(&path).unwrap();
    let (clock, spawner) = (ManualClock::default(), FakeSpawner::default());
    let attached = attach(&spawner, &FakeTransport::default())
        .with_env(crate::attach_common::test_env())
        .with_wait_clock(Arc::new(clock.clone()));
    let edge = Edge::new(Arc::new(RealTunnelTo(path)), Box::new(FakeTransfer::default()));
    (Host::start_with(&["vm-get"], spawner, attached, edge), clock, silent)
}

/// A change carries a key, a read has none.
fn op(host: &Host, id: &str, name: &str, args: Value) {
    let mut line = json!({ "type": "op", "id": id, "op": name, "args": args, "origin": "user" });
    if name != "cloud.port.list" {
        line["idempotency_key"] = json!(format!("k-{id}"));
    }
    host.send(&line);
}

fn result(host: &mut Host, id: &str) -> Value {
    loop {
        let line = host.next_within(crate::serve_common::WAIT);
        let line = line.unwrap_or_else(|| panic!("op {id} got no answer"));
        if line["type"] == "result" && line["id"] == id {
            return line;
        }
    }
}

/// Starts forward `1` and asks for the list until the forward waits for its machine: every list is
/// answered meanwhile.
fn forward_waits(host: &mut Host, clock: &ManualClock) {
    op(host, "1", "cloud.port.forward", json!({"machine": "vm_alpha01", "port": 3000}));
    for n in 0..1000 {
        let id = format!("list-{n}");
        op(host, &id, "cloud.port.list", json!({}));
        let list = result(host, &id);
        assert_eq!(list["ok"], true, "{list}");
        if !clock.pending_delays().is_empty() {
            break;
        }
    }
    assert_eq!(clock.pending_delays(), [Duration::from_secs(10)], "the whole wait has one limit");
}

/// No real time passes: the limit is the injected clock's.
#[test]
fn a_machine_that_never_answers_holds_no_other_op_and_ends_at_the_limit() {
    let (mut host, clock, _silent) = host_of_a_silent_machine("silent");
    forward_waits(&mut host, &clock);
    assert_eq!(clock.fire_all(), 1);
    let answer = result(&mut host, "1");
    assert_eq!(answer["error"]["code"], "cmux.cloud.port_refused", "{answer}");
    assert_eq!(answer["error"]["retryable"], true, "{answer}");
    let message = answer["error"]["message"].as_str().unwrap();
    assert!(
        message.ends_with("was not forwarded: the machine did not answer in time"),
        "{message}"
    );
    op(&host, "after", "cloud.port.list", json!({}));
    assert_eq!(result(&mut host, "after")["result"]["forwards"], json!([]));
}

#[test]
fn a_cancelled_forward_stops_waiting_for_its_machine() {
    let (mut host, clock, _silent) = host_of_a_silent_machine("cancel");
    forward_waits(&mut host, &clock);
    host.send(&json!({ "type": "op.cancel", "id": "1" }));
    assert_eq!(result(&mut host, "1")["error"]["code"], "cmux.op.cancelled");
    assert_eq!(clock.fire_all(), 0, "its timer is gone");
}

/// The same wait in the serve loop, with a machine that does answer.
#[test]
fn a_forward_in_the_serve_loop_answers_when_its_machine_does() {
    let path = socket_path("loop");
    let now = machine(&path, Machine::Echoes);
    let spawner = FakeSpawner::default();
    let attached =
        attach(&spawner, &FakeTransport::default()).with_env(crate::attach_common::test_env());
    let edge = Edge::new(Arc::new(RealTunnelTo(path)), Box::new(FakeTransfer::default()));
    let mut host = Host::start_with(&["vm-get"], spawner, attached, edge);
    op(&host, "1", "cloud.port.forward", json!({"machine": "vm_alpha01", "port": 3000}));
    let up = result(&mut host, "1");
    assert_eq!(
        (&up["result"]["state"], ping(&up["result"])),
        (&json!("up"), b"ping".to_vec()),
        "{up}"
    );
    *now.lock().unwrap() = Machine::TakesNoStreams;
    op(&host, "2", "cloud.port.forward", json!({"machine": "vm_alpha01", "port": 3001}));
    assert_eq!(result(&mut host, "2")["error"]["code"], "cmux.cloud.port_refused");
}
