//! Several owners: a stand-in daemon answers `remote.pipe` per owner as a good broker, one that
//! refuses the pipe, or one whose link is up but whose broker never answers (the stall the
//! progress check is for).

use super::*;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;

#[derive(Clone, Copy)]
enum Broker {
    /// Answers a ping `ok`, and any other line `broker:<line>`.
    Good,
    /// The daemon refuses the pipe (the owner is not reachable).
    Refused,
    /// The pipe opens; the broker never answers.
    Stalled,
}

/// A daemon socket in `dir` whose `remote.pipe` to owner `name` behaves as `brokers` says.
fn daemon(dir: &Path, brokers: Vec<(&'static str, Broker)>) -> PathBuf {
    let path = dir.join("daemon.sock");
    let listener = UnixListener::bind(&path).unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((conn, _)) = listener.accept().await else { return };
            let brokers = brokers.clone();
            tokio::spawn(async move {
                let mut conn = BufReader::new(conn);
                let mut line = String::new();
                if conn.read_line(&mut line).await.unwrap_or(0) == 0 {
                    return;
                }
                let req: Value = serde_json::from_str(&line).unwrap();
                let owner = req["params"]["machine"].as_str().unwrap_or("").to_owned();
                let kind = brokers.iter().find(|(n, _)| *n == owner).map(|(_, k)| *k);
                match kind {
                    None | Some(Broker::Refused) => {
                        let reply = json!({"jsonrpc": "2.0", "id": 1, "error": {"code": -32000,
                            "message": "not connected", "data": {"reason": "peer_unreachable"}}});
                        let _ = conn.get_mut().write_all(format!("{reply}\n").as_bytes()).await;
                    }
                    Some(kind) => {
                        let reply = json!({"jsonrpc": "2.0", "id": 1, "result": {}});
                        let _ = conn.get_mut().write_all(format!("{reply}\n").as_bytes()).await;
                        loop {
                            let mut line = String::new();
                            if conn.read_line(&mut line).await.unwrap_or(0) == 0 {
                                return;
                            }
                            if matches!(kind, Broker::Stalled) {
                                continue;
                            }
                            let answer = if line.contains("\"ping\"") {
                                format!("{{\"ok\":true,\"host\":\"{owner}\"}}\n")
                            } else {
                                format!("{owner}:{line}")
                            };
                            let _ = conn.get_mut().write_all(answer.as_bytes()).await;
                        }
                    }
                }
            });
        }
    });
    path
}

fn names(list: &[&str]) -> Vec<String> {
    list.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn a_connection_tries_healthy_then_unchecked_then_down_owners_each_in_the_given_order() {
    let owners = Owners::new(&names(&["cp-1", "cp-2", "huge-blue", "cosmic-gray", "cp-1"]), None);
    assert_eq!(owners.order(), names(&["cp-1", "cp-2", "huge-blue", "cosmic-gray"]), "no repeat");
    owners.note("cp-1", Err("stalled".into()));
    owners.note("huge-blue", Ok(Duration::from_millis(200)));
    owners.note("cosmic-gray", Ok(Duration::from_millis(900)));
    assert_eq!(owners.order(), names(&["huge-blue", "cosmic-gray", "cp-2", "cp-1"]));
    owners.note("cp-1", Ok(Duration::from_millis(220)));
    assert_eq!(owners.order()[0], "cp-1", "a recovered first choice is first again");
}

#[tokio::test]
async fn the_progress_check_counts_a_stalled_broker_behind_an_open_link_as_down() {
    let dir = tempfile::tempdir().unwrap();
    let sock = daemon(
        dir.path(),
        vec![("good", Broker::Good), ("refused", Broker::Refused), ("stalled", Broker::Stalled)],
    );
    assert!(check("good", &sock).await.is_ok());
    let refused = check("refused", &sock).await.unwrap_err();
    assert!(refused.contains("peer_unreachable"), "{refused}");
    let started = Instant::now();
    let stalled = check("stalled", &sock).await.unwrap_err();
    assert!(stalled.contains("no ping answer"), "{stalled}");
    assert!(started.elapsed() < HEALTH_BOUND + Duration::from_secs(2), "bounded");
}

#[tokio::test]
async fn a_call_fails_over_past_owners_that_are_down_and_the_records_say_why() {
    let dir = tempfile::tempdir().unwrap();
    let sock = daemon(
        dir.path(),
        vec![("cp-1", Broker::Stalled), ("cp-2", Broker::Refused), ("huge-blue", Broker::Good)],
    );
    let file = dir.path().join("broker-owners").join("carrier.sock.json");
    let owners = Arc::new(Owners::new(&names(&["cp-1", "cp-2", "huge-blue"]), Some(file.clone())));
    check_all(&owners, &sock).await;
    assert_eq!(owners.order(), names(&["huge-blue", "cp-1", "cp-2"]));

    // A lane-gh call through the forward's socket lands on the healthy owner.
    let listen = dir.path().join("carrier.sock");
    let listener = UnixListener::bind(&listen).unwrap();
    let (owners2, sock2) = (owners.clone(), sock.clone());
    tokio::spawn(async move {
        let (conn, _) = listener.accept().await.unwrap();
        carry_any(conn, &owners2, &sock2).await.unwrap();
    });
    let mut client = BufReader::new(UnixStream::connect(&listen).await.unwrap());
    client.get_mut().write_all(b"{\"op\":\"call\",\"tool\":\"get\"}\n").await.unwrap();
    let mut back = String::new();
    client.read_line(&mut back).await.unwrap();
    assert_eq!(back, "huge-blue:{\"op\":\"call\",\"tool\":\"get\"}\n");

    // The records are on disk beside the peer state, and seed the next run's verdicts.
    let saved: Vec<OwnerRecord> = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    let cp1 = saved.iter().find(|r| r.owner == "cp-1").unwrap();
    assert_eq!(cp1.healthy, Some(false));
    assert!(cp1.error.as_deref().unwrap_or("").contains("no ping answer"));
    let again = Owners::new(&names(&["cp-1", "cp-2", "huge-blue"]), Some(file));
    assert_eq!(again.order()[0], "huge-blue");
    assert_eq!(owners.records().iter().find(|r| r.owner == "huge-blue").unwrap().carried, 1);
}

#[tokio::test]
async fn an_owner_whose_pipe_will_not_open_is_passed_over_in_the_same_call() {
    let dir = tempfile::tempdir().unwrap();
    let sock = daemon(dir.path(), vec![("cp-1", Broker::Refused), ("cp-2", Broker::Good)]);
    // No check ran: both unchecked, so cp-1 is tried first and refuses.
    let owners = Arc::new(Owners::new(&names(&["cp-1", "cp-2"]), None));
    let listen = dir.path().join("f.sock");
    let listener = UnixListener::bind(&listen).unwrap();
    let (o, s) = (owners.clone(), sock.clone());
    tokio::spawn(async move {
        let (conn, _) = listener.accept().await.unwrap();
        carry_any(conn, &o, &s).await.unwrap();
    });
    let mut client = BufReader::new(UnixStream::connect(&listen).await.unwrap());
    client.get_mut().write_all(b"x\n").await.unwrap();
    let mut back = String::new();
    client.read_line(&mut back).await.unwrap();
    assert_eq!(back, "cp-2:x\n");
    assert_eq!(owners.order(), names(&["cp-2", "cp-1"]), "cp-1 marked down by the open");
}

#[tokio::test]
async fn with_every_owner_down_nothing_is_sent_and_the_call_says_why() {
    let dir = tempfile::tempdir().unwrap();
    let sock = daemon(dir.path(), vec![("cp-1", Broker::Refused)]);
    let owners = Owners::new(&names(&["cp-1", "cp-2"]), None);
    let (a, _b) = UnixStream::pair().unwrap();
    let err = carry_any(a, &owners, &sock).await.unwrap_err().to_string();
    assert!(err.contains("no owner's broker reachable"), "{err}");
    assert!(owners.records().iter().all(|r| r.healthy == Some(false)));
}

/// 2026-12-06 16:27-16:41Z: while the owners' daemon restarted, every open was refused
/// and the forward closed the client's socket unanswered. lane-gh, still writing a long
/// upload_pack request, got "[Errno 32] Broken pipe", read it as a dropped answer and asked by
/// rid six times. Now a call no owner took is answered busy, and its request is read to the end.
#[tokio::test]
async fn a_call_no_owner_took_reads_busy_instead_of_a_broken_pipe() {
    let dir = tempfile::tempdir().unwrap();
    let sock = daemon(dir.path(), vec![("cp-1", Broker::Refused)]);
    let gone = dir.path().join("no-daemon.sock");
    for daemon_at in [sock, gone] {
        let owners = Owners::new(&names(&["cp-1", "cp-2"]), None);
        let (a, b) = UnixStream::pair().unwrap();
        // Longer than the early bytes: the rest is still being written when the owners refuse.
        let args = json!({"request": "A".repeat(4 * EARLY_BYTES)});
        let request = format!("{}\n", json!({"op": "call", "tool": "upload_pack", "args": args}));
        let client = async move {
            let (read, mut write) = b.into_split();
            // A first piece within the early-bytes wait, the rest after it, as a slow writer.
            let (head, rest) = request.as_bytes().split_at(1024);
            write.write_all(head).await.unwrap();
            tokio::time::sleep(FIRST_BYTES_WAIT * 2).await;
            write.write_all(rest).await.expect("the whole request is written");
            let mut line = String::new();
            BufReader::new(read).read_line(&mut line).await.unwrap();
            line
        };
        let (carried, line) = tokio::join!(carry_any(a, &owners, &daemon_at), client);
        assert!(carried.unwrap_err().to_string().contains("no owner's broker reachable"));
        let answer: Value = serde_json::from_str(line.trim_end()).expect("one answer line");
        assert_eq!(answer["ok"], false);
        let error = answer["error"].as_str().unwrap();
        assert!(error.starts_with("busy:") && error.contains("nothing was started"), "{error}");
        assert_eq!(answer["retry_after"], 2);
    }
}

// RFD 0060 Weft move 3: a session is pointed at the daemon-held forward only while an owner's
// broker answered its last check, so a forward with no broker behind it never takes a session off
// the ssh socket.
#[tokio::test]
async fn the_held_socket_is_offered_only_while_an_owner_is_healthy() {
    let dir = tempfile::tempdir().unwrap();
    let listen = dir.path().join("carrier.sock");
    let down = daemon(dir.path(), vec![("cp-1", Broker::Stalled), ("cp-2", Broker::Refused)]);
    let owners = Owners::new(&names(&["cp-1", "cp-2"]), None);
    assert_eq!(healthy_socket(&listen, &owners), None, "unchecked owners are not healthy");
    check_all(&owners, &down).await;
    assert_eq!(healthy_socket(&listen, &owners), None, "every owner down");

    owners.note("cp-2", Ok(Duration::from_millis(200)));
    assert_eq!(healthy_socket(&listen, &owners), Some(listen.clone()));
    owners.note("cp-2", Err("no ping answer within 5 s".into()));
    assert_eq!(healthy_socket(&listen, &owners), None, "the last check decides");
}

#[test]
fn a_much_slower_healthy_owner_goes_behind_a_fast_one() {
    let owners = Owners::new(&names(&["datapacket-1", "huge-blue", "cp-1"]), None);
    owners.note("datapacket-1", Ok(Duration::from_millis(643)));
    owners.note("huge-blue", Ok(Duration::from_millis(76)));
    owners.note("cp-1", Err("stalled".into()));
    assert_eq!(owners.order(), names(&["huge-blue", "datapacket-1", "cp-1"]));
    owners.note("datapacket-1", Ok(Duration::from_millis(120)));
    assert_eq!(owners.order()[0], "datapacket-1", "within the band the given order holds");
}

#[test]
fn the_held_socket_sits_beside_lane_ghs_default() {
    let held = held_socket_path();
    assert!(held.ends_with(".cache/lane-gh/carrier.sock"), "{}", held.display());
}

#[test]
fn lane_gh_carrier_takes_machine_names_or_none() {
    use crate::config::Config;
    let mut config = Config::default();
    config.set("lane_gh_carrier", "huge-blue, cosmic-gray,huge-blue").unwrap();
    assert_eq!(config.lane_gh_carrier, Some(names(&["huge-blue", "cosmic-gray"])));
    let json = serde_json::to_value(&config).unwrap();
    assert_eq!(json["laneGhCarrier"], json!(["huge-blue", "cosmic-gray"]));
    for bad in ["/tmp/x.sock", "--socket", "a;b"] {
        assert!(config.set("lane_gh_carrier", bad).is_err(), "{bad}");
    }
    assert_eq!(config.lane_gh_carrier, Some(names(&["huge-blue", "cosmic-gray"])), "kept");
    config.set("lane-gh-carrier", "none").unwrap();
    assert_eq!(config.lane_gh_carrier, None);
    assert!(
        serde_json::to_value(&config).unwrap().get("laneGhCarrier").is_none(),
        "off by default"
    );
}

// The fallback on `broker.sock`: served over the carrier while no one else serves it.

const FAST: Duration = Duration::from_millis(50);

fn spawn_fallback(
    socket: PathBuf,
    owners: Vec<String>,
    daemon: PathBuf,
) -> tokio::task::JoinHandle<()> {
    let owners: Arc<dyn Fn() -> Vec<String> + Send + Sync> = Arc::new(move || owners.clone());
    let records = socket.with_file_name("owners.json");
    tokio::spawn(fallback(socket, owners, daemon, Some(records), FAST, FAST))
}

async fn call(socket: &Path) -> Option<String> {
    let conn = UnixStream::connect(socket).await.ok()?;
    let mut client = BufReader::new(conn);
    client.get_mut().write_all(b"{\"op\":\"call\",\"tool\":\"get\"}\n").await.ok()?;
    let mut back = String::new();
    tokio::time::timeout(Duration::from_secs(5), client.read_line(&mut back)).await.ok()?.ok()?;
    Some(back)
}

async fn until(what: &str, mut f: impl FnMut() -> bool) {
    let started = Instant::now();
    while !f() {
        assert!(started.elapsed() < Duration::from_secs(10), "never: {what}");
        tokio::time::sleep(FAST).await;
    }
}

#[tokio::test]
async fn a_dead_broker_socket_is_taken_and_carried_to_the_owner() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = daemon(dir.path(), vec![("cp-1", Broker::Good)]);
    let socket = dir.path().join("broker.sock");
    // A stale socket file no one listens on (the dead `ssh -R` forward's).
    drop(std::os::unix::net::UnixListener::bind(&socket).unwrap());
    assert_eq!(read_socket(&socket), SocketRead::Dead);
    let task = spawn_fallback(socket.clone(), names(&["cp-1"]), daemon);
    until("served", || read_socket(&socket) == SocketRead::Listening).await;
    assert_eq!(call(&socket).await.unwrap(), "cp-1:{\"op\":\"call\",\"tool\":\"get\"}\n");
    task.abort();
}

#[tokio::test]
async fn a_missing_broker_socket_is_taken_too() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = daemon(dir.path(), vec![("cp-1", Broker::Good)]);
    let socket = dir.path().join("broker.sock");
    assert_eq!(read_socket(&socket), SocketRead::Dead);
    let task = spawn_fallback(socket.clone(), names(&["cp-1"]), daemon);
    until("served", || read_socket(&socket) == SocketRead::Listening).await;
    task.abort();
}

#[tokio::test]
async fn a_listening_broker_socket_is_never_touched() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = daemon(dir.path(), vec![("cp-1", Broker::Good)]);
    let socket = dir.path().join("broker.sock");
    let ssh = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    ssh.set_nonblocking(true).unwrap();
    let before = socket_id(&socket);
    let task = spawn_fallback(socket.clone(), names(&["cp-1"]), daemon);
    tokio::time::sleep(FAST * 8).await;
    assert_eq!(socket_id(&socket), before, "the same file is there");
    // The probe connections are what reached it, never a carried call.
    task.abort();
}

#[tokio::test]
async fn the_fallback_yields_when_the_ssh_forward_rebinds_the_socket() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = daemon(dir.path(), vec![("cp-1", Broker::Good)]);
    let socket = dir.path().join("broker.sock");
    let task = spawn_fallback(socket.clone(), names(&["cp-1"]), daemon);
    until("served", || read_socket(&socket) == SocketRead::Listening).await;
    // The broker's prepare step: `rm -f vm_socket`, then `ssh -R` binds a new one.
    std::fs::remove_file(&socket).unwrap();
    let ssh = UnixListener::bind(&socket).unwrap();
    let ssh_id = socket_id(&socket);
    tokio::spawn(async move {
        loop {
            let Ok((mut conn, _)) = ssh.accept().await else { return };
            let _ = conn.write_all(b"ssh\n").await;
        }
    });
    tokio::time::sleep(FAST * 8).await;
    assert_eq!(socket_id(&socket), ssh_id, "the fallback left the rebound socket alone");
    assert_eq!(call(&socket).await.unwrap(), "ssh\n", "calls go to the ssh forward");
    task.abort();
}

#[tokio::test]
async fn with_no_owner_nothing_is_bound() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = daemon(dir.path(), vec![]);
    let socket = dir.path().join("broker.sock");
    let task = spawn_fallback(socket.clone(), vec![], daemon);
    tokio::time::sleep(FAST * 8).await;
    assert!(std::fs::symlink_metadata(&socket).is_err(), "no socket file");
    task.abort();
}

#[tokio::test]
async fn an_owner_whose_ping_failed_is_still_served() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = daemon(dir.path(), vec![("cp-1", Broker::Good)]);
    let socket = dir.path().join("broker.sock");
    // The last progress check said down (pings can time out while calls answer): the fallback
    // still serves it.
    let seeded = Owners::new(&names(&["cp-1"]), Some(socket.with_file_name("owners.json")));
    seeded.note("cp-1", Err("no ping answer within 5 s".into()));
    seeded.save();
    let task = spawn_fallback(socket.clone(), names(&["cp-1"]), daemon);
    until("served", || read_socket(&socket) == SocketRead::Listening).await;
    assert_eq!(call(&socket).await.unwrap(), "cp-1:{\"op\":\"call\",\"tool\":\"get\"}\n");
    task.abort();
}

#[test]
fn not_a_broker_client_runs_no_fallback() {
    let dir = tempfile::tempdir().unwrap();
    assert!(!is_broker_client(&dir.path().join("lane-gh").join("broker.sock")));
    std::fs::create_dir(dir.path().join("lane-gh")).unwrap();
    assert!(is_broker_client(&dir.path().join("lane-gh").join("broker.sock")));
    let scope = cmux_scope::Scope::new("test");
    assert!(!start_fallback(&scope, Some(false), Arc::new(Vec::new)), "laneGhFallback=false");
}

#[test]
fn fallback_owners_are_lane_gh_carrier_else_the_advertised_peers() {
    let advertised = || names(&["key-a", "key-b"]);
    assert_eq!(fallback_owners(Some(&names(&["cp-1"])), &advertised), names(&["cp-1"]));
    assert_eq!(fallback_owners(None, &advertised), names(&["key-a", "key-b"]));
    assert_eq!(fallback_owners(Some(&[]), &advertised), names(&["key-a", "key-b"]));
}

#[test]
fn lane_gh_fallback_takes_true_false_or_none() {
    let mut config = crate::config::Config::default();
    assert_eq!(config.lane_gh_fallback, None);
    config.set("lane_gh_fallback", "false").unwrap();
    assert_eq!(config.lane_gh_fallback, Some(false));
    config.set("lane-gh-fallback", "on").unwrap();
    assert_eq!(config.lane_gh_fallback, Some(true));
    assert!(config.set("lane_gh_fallback", "maybe").is_err());
    config.set("lane_gh_fallback", "none").unwrap();
    assert_eq!(config.lane_gh_fallback, None);
}

/// A broker reached straight over a socket on this machine (the home broker's `ssh -R` forward):
/// answers a ping `ok`, and any other line `direct:<line>`.
fn direct_broker(path: &Path) {
    let listener = UnixListener::bind(path).unwrap();
    tokio::spawn(async move {
        loop {
            let Ok((conn, _)) = listener.accept().await else { return };
            tokio::spawn(async move {
                let mut conn = BufReader::new(conn);
                loop {
                    let mut line = String::new();
                    if conn.read_line(&mut line).await.unwrap_or(0) == 0 {
                        return;
                    }
                    let answer = if line.contains("\"ping\"") {
                        "{\"ok\":true,\"host\":\"direct\"}\n".to_owned()
                    } else {
                        format!("direct:{line}")
                    };
                    let _ = conn.get_mut().write_all(answer.as_bytes()).await;
                }
            });
        }
    });
}

async fn one_call(owners: &Arc<Owners>, daemon: &Path, dir: &Path, name: &str) -> String {
    let listen = dir.join(name);
    let listener = UnixListener::bind(&listen).unwrap();
    let (owners, daemon) = (owners.clone(), daemon.to_path_buf());
    tokio::spawn(async move {
        let (conn, _) = listener.accept().await.unwrap();
        let _ = carry_any(conn, &owners, &daemon).await;
    });
    let mut client = BufReader::new(UnixStream::connect(&listen).await.unwrap());
    client.get_mut().write_all(b"{\"op\":\"call\",\"tool\":\"get\"}\n").await.unwrap();
    let mut back = String::new();
    client.read_line(&mut back).await.unwrap();
    back
}

#[tokio::test]
async fn an_ssh_socket_owner_carries_the_call_first_and_the_carrier_takes_over_when_it_ends() {
    // Leo: "if ssh is up then ok they can communicate". The home broker's `ssh -R` socket is the
    // first owner; the carrier's machine owner is behind it, in the same forward.
    let dir = tempfile::tempdir().unwrap();
    let sock = daemon(dir.path(), vec![("datapacket-1", Broker::Good)]);
    let ssh = dir.path().join("ssh.sock");
    direct_broker(&ssh);
    let owners = ssh.to_str().unwrap().to_owned();
    let owners = Arc::new(Owners::new(&[owners, "datapacket-1".to_owned()], None));
    assert!(check(ssh.to_str().unwrap(), &sock).await.is_ok(), "the ping runs over the socket");
    assert_eq!(one_call(&owners, &sock, dir.path(), "a.sock").await, "direct:{\"op\":\"call\",\"tool\":\"get\"}\n");

    // The ssh session ends: nothing listens there, the call is unsent, and the carrier takes it.
    std::fs::remove_file(&ssh).unwrap();
    assert_eq!(
        one_call(&owners, &sock, dir.path(), "b.sock").await,
        "datapacket-1:{\"op\":\"call\",\"tool\":\"get\"}\n"
    );
    let down = owners.records().into_iter().find(|r| r.owner.ends_with("ssh.sock")).unwrap();
    assert_eq!(down.healthy, Some(false));
}

#[test]
fn only_an_absolute_path_is_a_direct_owner() {
    assert!(direct_owner("/Users/cmux/.cache/lane-gh/ssh.sock").is_some());
    assert!(direct_owner("datapacket-1").is_none());
    assert!(direct_owner("ovh-1").is_none());
}
