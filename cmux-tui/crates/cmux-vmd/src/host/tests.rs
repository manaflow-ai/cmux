//! Tests of `host.rs`: its file stays under the god-file budget.

use super::*;

pub(super) fn machine(
    id: &str,
    state: RunState,
    on_disk: bool,
    since: u64,
    created: u64,
) -> MachineMeta {
    MachineMeta {
        id: id.into(),
        name: id.into(),
        image: "default".into(),
        vcpus: 2,
        mem_mib: 4096,
        labels: BTreeMap::new(),
        egress: Egress::None,
        slot: 1,
        pid: if on_disk { 0 } else { 42 },
        state,
        from_snapshot: None,
        created_unix_ms: created,
        on_disk,
        state_since_ms: since,
    }
}

#[test]
fn the_budget_skips_machines_paused_on_disk() {
    let ms = [
        machine("a", RunState::Running, false, 1, 1),
        machine("b", RunState::Paused, false, 1, 1),
        machine("c", RunState::Paused, true, 1, 1),
    ];
    assert_eq!(resident_mib(&ms), 2 * 4096);
    assert_eq!(resident_mib(&[]), 0);
}

#[test]
fn a_full_host_writes_out_the_longest_paused_in_memory_machine_first() {
    let ms = [
        machine("running", RunState::Running, false, 1, 1),
        machine("on-disk", RunState::Paused, true, 2, 1),
        machine("newer", RunState::Paused, false, 50, 1),
        machine("older", RunState::Paused, false, 10, 9),
        machine("older-tie-first", RunState::Paused, false, 10, 3),
    ];
    assert_eq!(eviction_candidate(&ms).as_deref(), Some("older-tie-first"));
    assert_eq!(eviction_candidate(&ms[..2]), None, "running and on-disk machines never qualify");
}

#[test]
fn a_restarted_daemon_keeps_live_and_on_disk_machines_only() {
    let dir = std::env::temp_dir().join(format!("cmux-vmd-classify-{}", std::process::id()));
    let pause = dir.join(PAUSE_DIR);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&pause).unwrap();
    let live = machine("m", RunState::Running, false, 1, 1);
    assert_eq!(classify(&live, Some(42), &pause), Found::Running);
    assert_eq!(classify(&live, Some(7), &pause), Found::Dead, "a reused pid is not ours");
    assert_eq!(classify(&live, None, &pause), Found::Dead);
    let disk = machine("m", RunState::Paused, true, 1, 1);
    assert_eq!(classify(&disk, None, &pause), Found::Dead, "no snapshot files: lost");
    std::fs::write(pause.join("vmstate"), b"x").unwrap();
    assert_eq!(classify(&disk, None, &pause), Found::Dead, "half a snapshot is lost too");
    std::fs::write(pause.join("mem"), b"x").unwrap();
    assert_eq!(classify(&disk, None, &pause), Found::OnDisk);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn meta_from_before_pause_to_disk_still_loads() {
    let old = json!({
        "id": "vm-1", "name": "vm-1", "image": "default", "vcpus": 2, "mem_mib": 4096,
        "slot": 3, "pid": 99, "state": "paused", "created_unix_ms": 5,
    });
    let m: MachineMeta = serde_json::from_value(old).unwrap();
    assert!(!m.on_disk);
    assert_eq!(m.state_since_ms, 0);
    assert_eq!(eviction_candidate([&m]).as_deref(), Some("vm-1"));
}

#[test]
fn disk_free_reads_the_filesystem() {
    assert!(disk_free_bytes(&std::env::temp_dir()).is_some());
    assert_eq!(disk_free_bytes(Path::new("/no/such/dir/cmux-vmd")), None);
}

#[test]
fn names_are_path_safe() {
    assert!(valid_name("ubuntu-24.04"));
    assert!(!valid_name("../etc"));
    assert!(!valid_name("a/b"));
    assert!(!valid_name(".hidden"));
    assert!(!valid_name(""));
}

#[test]
fn mmds_serves_the_machine_id_where_cmux_host_reads_it() {
    let id = new_id("vm");
    let data = mmds_data(&id);
    assert_eq!(data["latest"]["meta-data"]["instance-id"], id.as_str());
    let cfg = mmds_config();
    assert_eq!(cfg["version"], "V2");
    assert_eq!(cfg["network_interfaces"], json!(["eth0"]));
    // cmux-host accepts only [A-Za-z0-9._-]{1,128} as an instance id.
    assert!(id.len() <= 128);
    assert!(id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')));
}

/// A stand-in for Firecracker's vsock bridge and one guest agent connection: answers the
/// `CONNECT` line, reads one framed request, replies `reply(req)` and hands the request back.
fn fake_agent(
    name: &str,
    reply: fn(&GuestRequest) -> GuestResponse,
) -> (PathBuf, tokio::sync::oneshot::Receiver<GuestRequest>) {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    let dir =
        std::env::temp_dir().join(format!("cmux-vmd-clock-test-{}-{name}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let sock = dir.join("v.sock");
    let _ = std::fs::remove_file(&sock);
    let listener = tokio::net::UnixListener::bind(&sock).unwrap();
    let (tx, rx) = tokio::sync::oneshot::channel();
    tokio::spawn(async move {
        let (s, _) = listener.accept().await.unwrap();
        let mut s = BufReader::new(s);
        let mut line = String::new();
        s.read_line(&mut line).await.unwrap();
        assert_eq!(line, format!("CONNECT {}\n", crate::proto::GUEST_AGENT_PORT));
        s.get_mut().write_all(b"OK 1073741824\n").await.unwrap();
        let mut len = [0u8; 4];
        s.read_exact(&mut len).await.unwrap();
        let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
        s.read_exact(&mut body).await.unwrap();
        let req: GuestRequest = serde_json::from_slice(&body).unwrap();
        let out = serde_json::to_vec(&reply(&req)).unwrap();
        s.get_mut().write_all(&(out.len() as u32).to_be_bytes()).await.unwrap();
        s.get_mut().write_all(&out).await.unwrap();
        let _ = tx.send(req);
    });
    (dir, rx)
}

fn unix_ns_now() -> u64 {
    u64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()).unwrap()
}

/// A guest restored from a snapshot an hour old: the resume step sends it the host's time,
/// and the guest's answer (how far its clock moved) reaches the timings.
#[tokio::test]
async fn a_resumed_guest_gets_the_hosts_clock() {
    let (dir, seen) = fake_agent("set", |req| match req {
        GuestRequest::SetClock { unix_ns } => GuestResponse::Clock {
            stepped_ns: crate::proto::clock_step_ns(unix_ns - 3_600_000_000_000, *unix_ns),
        },
        _ => GuestResponse::Error { message: "not set_clock".into() },
    });
    let before = unix_ns_now();
    let clock = sync_clock(&dir.join("v.sock")).await;
    let after = unix_ns_now();
    assert_eq!(clock["stepped_ms"], 3_600_000, "{clock}");
    let GuestRequest::SetClock { unix_ns } = seen.await.unwrap() else {
        panic!("the host sent something other than set_clock")
    };
    assert!((before..=after).contains(&unix_ns), "{before} <= {unix_ns} <= {after}");
    std::fs::remove_dir_all(&dir).unwrap();
}

/// An agent from before set_clock answers "bad request": the resume still succeeds, and the
/// timings say why the clock was not set.
#[tokio::test]
async fn an_old_agent_without_set_clock_does_not_fail_the_resume() {
    let (dir, _seen) = fake_agent("old", |_| GuestResponse::Error {
        message: "bad request: unknown variant `set_clock`".into(),
    });
    let clock = sync_clock(&dir.join("v.sock")).await;
    assert!(clock["error"].as_str().unwrap().contains("unknown variant"), "{clock}");
    std::fs::remove_dir_all(&dir).unwrap();
}

/// A stand-in for one machine on a host, with no Firecracker or KVM: `api.sock` answers every
/// Firecracker API call 204 and records "METHOD PATH BODY", `v.sock` answers every guest
/// connection (set_clock with a 0 step, exec with exit 0 and "hi").
pub(super) struct FakeMachine {
    pub(super) host: Arc<Host>,
    pub(super) id: String,
    fc_calls: Arc<Mutex<Vec<String>>>,
    pub(super) root: PathBuf,
}

pub(super) async fn fake_machine(
    name: &str,
    state: RunState,
    labels: &[(&str, &str)],
    idle_s: u64,
) -> FakeMachine {
    use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
    let root =
        std::env::temp_dir().join(format!("cmux-vmd-idle-test-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let id = format!("vm-{name}");
    let dir = root.join("machines").join(&id);
    std::fs::create_dir_all(&dir).unwrap();
    let fc_calls = Arc::new(Mutex::new(Vec::new()));
    let api = tokio::net::UnixListener::bind(dir.join("api.sock")).unwrap();
    let seen = Arc::clone(&fc_calls);
    tokio::spawn(async move {
        while let Ok((mut s, _)) = api.accept().await {
            let mut buf = Vec::new();
            let mut chunk = [0u8; 4096];
            let (head, mut body) = loop {
                let n = s.read(&mut chunk).await.unwrap();
                buf.extend_from_slice(&chunk[..n]);
                if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break (String::from_utf8_lossy(&buf[..i]).to_string(), buf[i + 4..].to_vec());
                }
            };
            let len: usize = head
                .lines()
                .find_map(|l| {
                    l.strip_prefix("Content-Length: ").and_then(|v| v.trim().parse().ok())
                })
                .unwrap_or(0);
            while body.len() < len {
                let n = s.read(&mut chunk).await.unwrap();
                body.extend_from_slice(&chunk[..n]);
            }
            let line = head
                .lines()
                .next()
                .unwrap_or_default()
                .rsplit_once(' ')
                .map(|x| x.0)
                .unwrap_or_default();
            seen.lock().unwrap().push(format!("{line} {}", String::from_utf8_lossy(&body)));
            s.write_all(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n").await.unwrap();
        }
    });
    let vs = tokio::net::UnixListener::bind(dir.join("v.sock")).unwrap();
    tokio::spawn(async move {
        while let Ok((s, _)) = vs.accept().await {
            tokio::spawn(async move {
                let mut s = BufReader::new(s);
                let mut line = String::new();
                s.read_line(&mut line).await.unwrap();
                s.get_mut().write_all(b"OK 1073741824\n").await.unwrap();
                let mut len = [0u8; 4];
                s.read_exact(&mut len).await.unwrap();
                let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
                s.read_exact(&mut body).await.unwrap();
                let reply = match serde_json::from_slice::<GuestRequest>(&body).unwrap() {
                    GuestRequest::SetClock { .. } => GuestResponse::Clock { stepped_ns: 0 },
                    GuestRequest::Exec { .. } => GuestResponse::Exec {
                        exit_code: 0,
                        stdout: B64.encode("hi"),
                        stderr: String::new(),
                    },
                    _ => GuestResponse::Ok,
                };
                let out = serde_json::to_vec(&reply).unwrap();
                s.get_mut().write_all(&(out.len() as u32).to_be_bytes()).await.unwrap();
                s.get_mut().write_all(&out).await.unwrap();
            });
        }
    });
    let host = Arc::new(Host {
        cfg: Config { root: root.clone(), idle_pause_seconds: idle_s, ..Config::default() },
        state: Mutex::new(State::default()),
        scope: cmux_scope::Scope::new("cmux-vmd idle test"),
        warm_wanted: Arc::new(tokio::sync::Notify::new()),
    });
    let meta = MachineMeta {
        id: id.clone(),
        name: id.clone(),
        image: "default".into(),
        vcpus: 2,
        mem_mib: 1024,
        labels: labels.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
        egress: Egress::None,
        slot: 0,
        pid: 1,
        state,
        from_snapshot: None,
        created_unix_ms: now_ms(),
        on_disk: false,
        state_since_ms: now_ms(),
    };
    host.lock_state().machines.insert(id.clone(), meta);
    FakeMachine { host, id, fc_calls, root }
}

/// S3 of the security review: a jailed machine's meta (pid, slot, egress the daemon trusts)
/// is outside the chroot the jail can write, and its sockets are in the one dir it owns.
#[test]
fn a_jailed_machines_meta_lives_outside_its_chroot() {
    let root = PathBuf::from("/tmp/cmux-vmd-meta-test");
    let host = Host {
        cfg: Config {
            root: root.clone(),
            jail: Some(jail::Jail::new("/usr/local/bin/jailer".into())),
            ..Config::default()
        },
        state: Mutex::new(State::default()),
        scope: cmux_scope::Scope::new("cmux-vmd meta test"),
        warm_wanted: Arc::new(tokio::sync::Notify::new()),
    };
    let chroot = host.machine_dir("m1");
    let meta = host.meta_path("m1");
    assert_eq!(meta, root.join("jail-meta").join("m1.json"));
    assert!(!meta.starts_with(chroot.parent().unwrap()), "{} in the jail", meta.display());
    assert_eq!(host.api_sock(&chroot), chroot.join("run").join("api.sock"));
    assert_eq!(host.vsock_path(&chroot), chroot.join("run").join("v.sock"));
    assert_eq!(host.vsock_uds(), "run/v.sock");
}

fn exec_echo() -> ExecRequest {
    ExecRequest {
        program: "echo".into(),
        args: vec!["hi".into()],
        timeout_ms: 5000,
        ..Default::default()
    }
}

/// Resume on demand: an exec on a paused machine resumes it and answers, where it used to
/// refuse with "cannot exec on a paused machine".
#[tokio::test]
async fn an_exec_on_a_paused_machine_resumes_it_and_runs() {
    let m = fake_machine("ondemand", RunState::Paused, &[], 0).await;
    let t = Instant::now();
    let (code, out, _) = m.host.exec(&m.id, exec_echo()).await.unwrap();
    let wake_ms = ms(t);
    assert_eq!((code, out.as_slice()), (0, b"hi".as_slice()));
    assert_eq!(m.host.get(&m.id).unwrap().state, RunState::Running);
    let calls = m.fc_calls.lock().unwrap().clone();
    assert_eq!(calls, vec![r#"PATCH /vm {"state":"Resumed"}"#.to_owned()], "{calls:?}");
    // The resume is written through, so a restarted daemon reads the machine as running.
    let meta: MachineMeta = serde_json::from_slice(
        &std::fs::read(m.root.join("machines").join(&m.id).join("meta.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(meta.state, RunState::Running);
    eprintln!("resume-on-demand exec, fake vmm: {wake_ms} ms");
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// Idle pause between tool calls: a machine that opted in pauses once its window passes with
/// no guest call, not before, and the next exec wakes it.
#[tokio::test]
async fn an_opted_in_machine_pauses_when_idle_and_wakes_on_the_next_exec() {
    let m = fake_machine("idle", RunState::Running, &[(IDLE_PAUSE_LABEL, "5")], 0).await;
    let t0 = Instant::now();
    assert!(m.host.pause_idle(t0).await.is_empty(), "first sight starts the window");
    assert!(m.host.pause_idle(t0 + Duration::from_secs(4)).await.is_empty());
    assert_eq!(m.host.pause_idle(t0 + Duration::from_secs(5)).await, vec![m.id.clone()]);
    assert_eq!(m.host.get(&m.id).unwrap().state, RunState::Paused);
    m.host.exec(&m.id, exec_echo()).await.unwrap();
    assert_eq!(m.host.get(&m.id).unwrap().state, RunState::Running);
    // The exec restarted the window.
    let after = Instant::now();
    assert!(m.host.pause_idle(after + Duration::from_secs(4)).await.is_empty());
    assert_eq!(m.host.pause_idle(after + Duration::from_secs(6)).await, vec![m.id.clone()]);
    let calls = m.fc_calls.lock().unwrap().clone();
    assert_eq!(
        calls,
        vec![
            r#"PATCH /vm {"state":"Paused"}"#.to_owned(),
            r#"PATCH /vm {"state":"Resumed"}"#.to_owned(),
            r#"PATCH /vm {"state":"Paused"}"#.to_owned(),
        ]
    );
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// Off by default: with no label and no host window nothing pauses, however long it idles.
#[tokio::test]
async fn idle_pause_is_off_unless_asked() {
    let m = fake_machine("off", RunState::Running, &[], 0).await;
    let t0 = Instant::now();
    m.host.pause_idle(t0).await;
    assert!(m.host.pause_idle(t0 + Duration::from_secs(86_400)).await.is_empty());
    assert!(m.fc_calls.lock().unwrap().is_empty());
    // The host's window applies to every machine without its own label.
    let h = fake_machine("hostwide", RunState::Running, &[], 30).await;
    h.host.pause_idle(t0).await;
    assert_eq!(h.host.pause_idle(t0 + Duration::from_secs(30)).await, vec![h.id.clone()]);
    std::fs::remove_dir_all(&m.root).unwrap();
    std::fs::remove_dir_all(&h.root).unwrap();
}

/// A guest call in flight holds the machine awake past its window.
#[tokio::test]
async fn a_call_in_flight_is_never_paused_under() {
    let m = fake_machine("busy", RunState::Running, &[(IDLE_PAUSE_LABEL, "1")], 0).await;
    let t0 = Instant::now();
    m.host.pause_idle(t0).await;
    let call = m.host.begin_guest_call(&m.id, "exec on").await.unwrap();
    assert!(m.host.pause_idle(t0 + Duration::from_secs(60)).await.is_empty());
    drop(call);
    let after = Instant::now();
    assert_eq!(m.host.pause_idle(after + Duration::from_secs(1)).await, vec![m.id.clone()]);
    std::fs::remove_dir_all(&m.root).unwrap();
}

#[test]
fn ids_are_path_safe() {
    assert!(valid_name(&new_id("vm")));
}

/// P2: a model wait pauses a running machine in memory and its reply resumes it; the fake's
/// Firecracker sees Paused then Resumed.
#[tokio::test]
async fn a_model_wait_pauses_in_memory_and_the_reply_resumes() {
    let m = fake_machine("p2", RunState::Running, &[], 0).await;
    assert!(m.host.model_wait_begin(0).await);
    assert_eq!(m.host.machine(&m.id).unwrap().state, RunState::Paused);
    assert!(m.host.model_wait_end(0).await);
    assert_eq!(m.host.machine(&m.id).unwrap().state, RunState::Running);
    let calls = m.fc_calls.lock().unwrap().join("\n");
    let p = calls.find("Paused").expect("paused");
    let r = calls.find("Resumed").expect("resumed");
    assert!(p < r, "{calls}");
    // A slot with no machine is a no-op.
    assert!(!m.host.model_wait_begin(9).await);
    assert!(!m.host.model_wait_end(9).await);
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// The reply resumes only a machine the wait paused: one paused by hand stays paused.
#[tokio::test]
async fn a_reply_leaves_a_hand_paused_machine_paused() {
    let m = fake_machine("byhand", RunState::Paused, &[], 0).await;
    assert!(!m.host.model_wait_begin(0).await);
    assert!(!m.host.model_wait_end(0).await);
    assert_eq!(m.host.machine(&m.id).unwrap().state, RunState::Paused);
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// An exec blocked on a model reply does not hold the machine awake for idle pause; an exec
/// with no model wait does.
#[tokio::test]
async fn an_exec_blocked_on_the_model_is_not_busy() {
    let m = fake_machine("blocked", RunState::Running, &[(IDLE_PAUSE_LABEL, "1")], 0).await;
    let t0 = Instant::now();
    m.host.pause_idle(t0).await;
    let call = m.host.begin_guest_call(&m.id, "exec on").await.unwrap();
    assert!(m.host.pause_idle(t0 + Duration::from_secs(60)).await.is_empty());
    m.host.lock_state().model_waiting.insert(m.id.clone(), 1);
    assert_eq!(
        m.host.pause_idle(Instant::now() + Duration::from_secs(60)).await,
        vec![m.id.clone()]
    );
    drop(call);
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// A machine paused in memory past `disk_pause_seconds` is due for writing out; one paused
/// less long, or with the window off, is not. (The write itself is covered by the pause-to-disk
/// tests; here the fake has no snapshot to write, so only the choice is checked.)
#[tokio::test]
async fn only_a_long_pause_is_written_out() {
    let m = fake_machine("long", RunState::Paused, &[], 0).await;
    let since = m.host.machine(&m.id).unwrap().state_since_ms;
    let host = &m.host;
    assert_eq!(host.config().disk_pause_seconds, 120);
    // 119 s in: not due, nothing tried.
    let before = m.fc_calls.lock().unwrap().len();
    assert!(host.write_out_long_paused(since + 119_000).await.is_empty());
    assert_eq!(m.fc_calls.lock().unwrap().len(), before);
    // 120 s in: due, so the write is tried (the fake's snapshot call is recorded).
    host.write_out_long_paused(since + 120_000).await;
    assert!(m.fc_calls.lock().unwrap().len() > before, "write-out was not tried");
    std::fs::remove_dir_all(&m.root).unwrap();
}

#[test]
fn the_p2_defaults() {
    let c = Config::default();
    assert_eq!(c.idle_pause_seconds, 2);
    assert_eq!(c.disk_pause_seconds, 120);
    assert!(c.pause_on_model_wait);
}
