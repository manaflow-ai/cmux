//! Tests of `host.rs`: its file stays under the god-file budget.

use super::*;
use crate::health::LostReason;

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
        dirty_base: false,
        own_mem: false,
        lost: None,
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
    fake_machine_with(name, state, labels, idle_s, Config::default(), answer).await
}

/// The default fake guest: every request answers at once.
fn answer(req: &GuestRequest) -> Option<GuestResponse> {
    Some(match req {
        GuestRequest::SetClock { .. } => GuestResponse::Clock { stepped_ns: 0 },
        GuestRequest::Ping => GuestResponse::Pong { uptime_ms: 1, health: None },
        GuestRequest::Exec { .. } => GuestResponse::Exec {
            exit_code: 0,
            stdout: B64.encode("hi"),
            stderr: String::new(),
            signal: None,
            oom_killed: false,
            disk_full: false,
        },
        _ => GuestResponse::Ok,
    })
}

/// [`fake_machine`] with the host's `cfg` (its root replaced) and a guest that answers each
/// request with `guest`'s reply, or never when it returns None (a wedged guest).
async fn fake_machine_with(
    name: &str,
    state: RunState,
    labels: &[(&str, &str)],
    idle_s: u64,
    cfg: Config,
    guest: fn(&GuestRequest) -> Option<GuestResponse>,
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
                let n = s.read(&mut chunk).await.unwrap_or(0);
                if n == 0 {
                    // A liveness probe (the watchdog's connect) closes without a request.
                    break (String::new(), Vec::new());
                }
                buf.extend_from_slice(&chunk[..n]);
                if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break (String::from_utf8_lossy(&buf[..i]).to_string(), buf[i + 4..].to_vec());
                }
            };
            if head.is_empty() {
                continue;
            }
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
                let req = serde_json::from_slice::<GuestRequest>(&body).unwrap();
                let Some(reply) = guest(&req) else {
                    std::future::pending::<()>().await;
                    return;
                };
                let out = serde_json::to_vec(&reply).unwrap();
                s.get_mut().write_all(&(out.len() as u32).to_be_bytes()).await.unwrap();
                s.get_mut().write_all(&out).await.unwrap();
            });
        }
    });
    let host = Arc::new(Host {
        cfg: Config { root: root.clone(), idle_pause_seconds: idle_s, ..cfg },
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
        dirty_base: false,
        own_mem: false,
        lost: None,
    };
    host.lock_state().machines.insert(id.clone(), meta);
    FakeMachine { host, id, fc_calls, root }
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
    let (code, out, _, _) = m.host.exec(&m.id, exec_echo()).await.unwrap();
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

fn fast_watchdog() -> Config {
    Config {
        watchdog_interval: Duration::from_millis(40),
        watchdog_ping_timeout: Duration::from_millis(40),
        watchdog_strikes: 3,
        ..Config::default()
    }
}

fn wedged(_: &GuestRequest) -> Option<GuestResponse> {
    None
}

/// A wedged guest (exec and pings never answer) ends the exec in strikes x interval with
/// work_machine_lost "wedged", not after its timeout; the machine stays lost, later calls fail
/// at once with the same reason, and a restarted daemon reads it from meta.json.
#[tokio::test]
async fn a_wedged_guest_ends_the_exec_with_why_instead_of_hanging() {
    let m = fake_machine_with("wedged", RunState::Running, &[], 0, fast_watchdog(), wedged).await;
    let t = Instant::now();
    let mut req = exec_echo();
    req.timeout_ms = 0; // would wait an hour before
    let err = m.host.exec(&m.id, req).await.unwrap_err();
    let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
    assert_eq!(lost.reason, LostReason::Wedged);
    assert!(err.to_string().contains("stopped answering"), "{err}");
    assert!(err.to_string().contains("/replace"), "{err}");
    assert!(t.elapsed() < Duration::from_secs(5), "{:?}", t.elapsed());
    let t = Instant::now();
    let again = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
    assert!(matches!(again, VmdError::WorkMachineLost(_)), "{again}");
    assert!(t.elapsed() < Duration::from_millis(100));
    let meta: MachineMeta = serde_json::from_slice(
        &std::fs::read(m.root.join("machines").join(&m.id).join("meta.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(meta.lost.map(|l| l.reason), Some(LostReason::Wedged));
    let api = crate::server::ApiError::from(again);
    assert_eq!((api.0.as_u16(), api.1), (502, "work_machine_lost"));
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// The kernel's own words decide the reason: a wedged guest whose console shows the OOM killer
/// is "oom", and its replacement would get twice the memory.
#[tokio::test]
async fn a_guest_wedged_by_the_oom_killer_says_out_of_memory() {
    let m = fake_machine_with("oom", RunState::Running, &[], 0, fast_watchdog(), wedged).await;
    std::fs::write(
        m.root.join("machines").join(&m.id).join("console.log"),
        "[  12.3] Out of memory: Killed process 412 (node) total-vm:9000000kB\n",
    )
    .unwrap();
    let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
    let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
    assert_eq!(lost.reason, LostReason::Oom);
    assert!(lost.console_tail.contains("Killed process 412"));
    assert!(err.to_string().contains("twice the memory"), "{err}");
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// A VM process that ends mid-call (api.sock gone) is "crashed" within one interval.
#[tokio::test]
async fn a_vm_that_dies_mid_exec_says_crashed() {
    let m = fake_machine_with("crash", RunState::Running, &[], 0, fast_watchdog(), wedged).await;
    std::fs::remove_file(m.root.join("machines").join(&m.id).join("api.sock")).unwrap();
    let t = Instant::now();
    let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
    let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
    assert_eq!(lost.reason, LostReason::Crashed);
    assert!(t.elapsed() < Duration::from_secs(2), "{:?}", t.elapsed());
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// The guest closes an exec's connection at once: the kernel took the VM down under it.
fn drops_exec(req: &GuestRequest) -> Option<GuestResponse> {
    assert!(!matches!(req, GuestRequest::Exec { .. }), "the VM died under the exec");
    answer(req)
}

/// The real-VM drill's OOM: the exec's connection breaks (an early EOF) a moment before the
/// VM process is gone. The caller hears work_machine_lost "oom" from the console, not a bare
/// backend error.
#[tokio::test]
async fn an_exec_whose_vm_dies_just_after_its_connection_says_why() {
    let m = fake_machine_with("eof-oom", RunState::Running, &[], 0, Config::default(), drops_exec)
        .await;
    let dir = m.root.join("machines").join(&m.id);
    std::fs::write(dir.join("console.log"), "[ 3.1] Out of memory: Killed process 77 (sh)\n")
        .unwrap();
    let api = dir.join("api.sock");
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        std::fs::remove_file(api).unwrap();
    });
    let t = Instant::now();
    let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
    let VmdError::WorkMachineLost(lost) = &err else { panic!("{err}") };
    assert_eq!(lost.reason, LostReason::Oom);
    assert!(err.to_string().contains("twice the memory"), "{err}");
    assert!(t.elapsed() < BROKEN_CALL_GRACE, "{:?}", t.elapsed());
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// A broken exec connection on a VM that stays up is a backend error after the grace, and the
/// machine is not marked lost.
#[tokio::test]
async fn a_broken_exec_on_a_live_vm_stays_a_backend_error() {
    let m = fake_machine_with("eof-live", RunState::Running, &[], 0, Config::default(), drops_exec)
        .await;
    let err = m.host.exec(&m.id, exec_echo()).await.unwrap_err();
    assert!(matches!(err, VmdError::Backend(_)), "{err}");
    assert!(m.host.machine(&m.id).unwrap().lost.is_none());
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// A slow command on a healthy guest is not lost: pings keep answering while exec runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_slow_exec_on_a_healthy_guest_is_not_lost() {
    fn slow(req: &GuestRequest) -> Option<GuestResponse> {
        if matches!(req, GuestRequest::Exec { .. }) {
            std::thread::sleep(Duration::from_millis(400));
        }
        answer(req)
    }
    let m = fake_machine_with("slow", RunState::Running, &[], 0, fast_watchdog(), slow).await;
    let (code, out, _, facts) = m.host.exec(&m.id, exec_echo()).await.unwrap();
    assert_eq!((code, out.as_slice()), (0, b"hi".as_slice()));
    assert!(facts.is_empty());
    assert!(m.host.get(&m.id).unwrap().lost.is_none());
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// An exec the OOM killer ended says so beside its exit code.
#[tokio::test]
async fn an_oom_killed_command_says_so() {
    fn killed(req: &GuestRequest) -> Option<GuestResponse> {
        Some(match req {
            GuestRequest::Exec { .. } => GuestResponse::Exec {
                exit_code: -1,
                stdout: String::new(),
                stderr: String::new(),
                signal: Some(9),
                oom_killed: true,
                disk_full: false,
            },
            other => return answer(other),
        })
    }
    let k =
        fake_machine_with("oomkill2", RunState::Running, &[], 0, Config::default(), killed).await;
    let (_, _, _, facts) = k.host.exec(&k.id, exec_echo()).await.unwrap();
    assert_eq!((facts.signal, facts.oom_killed), (Some(9), true));
    assert!(facts.note.as_deref().is_some_and(|n| n.contains("memory")), "{facts:?}");
    let mut out = json!({"exit_code": -1});
    crate::server::merge_facts(&mut out, &facts);
    assert_eq!(out["oom_killed"], true);
    assert!(k.host.get(&k.id).unwrap().lost.is_none(), "the machine itself is fine");
    std::fs::remove_dir_all(&k.root).unwrap();
}

/// The raw-output reply carries the same facts: an OOM kill is told on either path.
#[tokio::test]
async fn an_oom_killed_command_says_so_over_raw_output() {
    fn killed(req: &GuestRequest) -> Option<GuestResponse> {
        Some(match req {
            GuestRequest::Exec { raw_output: true, .. } => GuestResponse::ExecRaw {
                exit_code: -1,
                stdout_len: 0,
                stderr_len: 0,
                signal: Some(9),
                oom_killed: true,
                disk_full: true,
            },
            other => return answer(other),
        })
    }
    let cfg = Config { raw_guest_io: true, ..Config::default() };
    let k = fake_machine_with("oomkillraw", RunState::Running, &[], 0, cfg, killed).await;
    let (code, _, _, facts) = k.host.exec(&k.id, exec_echo()).await.unwrap();
    assert_eq!((code, facts.signal, facts.oom_killed, facts.disk_full), (-1, Some(9), true, true));
    std::fs::remove_dir_all(&k.root).unwrap();
}

#[test]
fn ids_are_path_safe() {
    assert!(valid_name(&new_id("vm")));
}

#[test]
fn meta_from_before_diff_pause_writes_its_next_pause_in_full() {
    let old = json!({
        "id": "vm-1", "name": "vm-1", "image": "default", "vcpus": 2, "mem_mib": 4096,
        "slot": 3, "pid": 99, "state": "running", "created_unix_ms": 5, "from_snapshot": "s-1",
    });
    let m: MachineMeta = serde_json::from_value(old).unwrap();
    assert!(!m.dirty_base, "no dirty log to diff against: full");
    assert!(!m.own_mem, "still maps its snapshot: the collector holds s-1");
    let snap = json!({
        "id": "s-1", "source_machine": "vm-0", "image": "default", "vcpus": 2, "mem_mib": 4096,
        "created_unix_ms": 7,
    });
    let s: SnapshotMeta = serde_json::from_value(snap).unwrap();
    assert_eq!(s.last_used_unix_ms, 0);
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

/// A stand-in for a Firecracker that was killed but is slow to go: a child process that
/// listens on `api` itself (so the socket's peer pid is the child's), and a grandchild that
/// holds the same listening socket open for `linger_s` more seconds after the child is killed.
/// A connect to `api` keeps succeeding for that long, as it does to a real VMM whose guest
/// memory is still being freed. Returns the child's pid once the socket answers.
#[cfg(target_os = "linux")]
async fn lingering_vmm(api: &Path, linger_s: u32) -> u32 {
    use std::os::unix::ffi::OsStrExt;
    let _ = std::fs::remove_file(api);
    let bytes = api.as_os_str().as_bytes();
    // SAFETY: an all-zero sockaddr_un is a valid value; the path is copied in below.
    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    assert!(bytes.len() < addr.sun_path.len(), "socket path too long for the test");
    for (dst, src) in addr.sun_path.iter_mut().zip(bytes) {
        *dst = *src as libc::c_char;
    }
    let len = libc::socklen_t::try_from(size_of::<libc::sockaddr_un>()).unwrap();
    // SAFETY: fork(2); the child calls only async-signal-safe functions (socket, bind, listen,
    // close_range, fork, usleep, sleep, pause, _exit) on memory prepared above, and never returns into the test.
    let pid = unsafe { libc::fork() };
    assert!(pid >= 0, "fork failed");
    if pid == 0 {
        // SAFETY: as above; `addr` is a valid sockaddr_un of length `len`.
        unsafe {
            // Drop every descriptor inherited from the test process: a socket of another
            // test running beside this one would otherwise stay open in the stand-in.
            libc::syscall(libc::SYS_close_range, 3 as libc::c_uint, libc::c_uint::MAX, 0);
            let fd = libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0);
            if fd < 0 || libc::bind(fd, (&raw const addr).cast::<libc::sockaddr>(), len) != 0 {
                libc::_exit(1);
            }
            let me = libc::getpid();
            if libc::fork() == 0 {
                // The grandchild: outlives the kill of its parent, holding the socket. It
                // keeps none of the test's output pipes, so the test run does not wait on it.
                libc::close(0);
                libc::close(1);
                libc::close(2);
                while libc::getppid() == me {
                    libc::usleep(10_000);
                }
                libc::sleep(linger_s);
                libc::_exit(0);
            }
            // Listen only once the grandchild holds the socket: the test kills this process as
            // soon as the socket answers.
            if libc::listen(fd, 64) != 0 {
                libc::_exit(1);
            }
            loop {
                libc::pause();
            }
        }
    }
    let pid = u32::try_from(pid).unwrap();
    for _ in 0..500 {
        if cmd::firecracker_pid(api).await == Some(pid) {
            return pid;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("the stand-in VMM never listened on {}", api.display());
}

/// The scw disk-pause loss: the snapshot is written, the VMM is killed, and its API socket
/// still answers for a while (a large guest being freed). The write-out must keep the snapshot
/// and take the machine as paused on disk, not discard the only copy and say "left it in
/// memory" for a process that is already going.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_killed_vmm_that_still_answers_keeps_its_snapshot() {
    let m = fake_machine("slowexit", RunState::Paused, &[], 0).await;
    let dir = m.host.machine_dir(&m.id);
    let api = m.host.api_sock(&dir);
    let pid = lingering_vmm(&api, 2).await;
    m.host.lock_state().machines.get_mut(&m.id).unwrap().pid = pid;
    let next = dir.join(PAUSE_NEXT_DIR);
    std::fs::create_dir_all(&next).unwrap();
    std::fs::write(next.join("mem"), b"guest memory").unwrap();
    std::fs::write(next.join(diskstate::COMPLETE), b"").unwrap();
    std::fs::write(next.join("vmstate"), b"state").unwrap();
    let meta = m.host.machine(&m.id).unwrap();

    let t = Instant::now();
    let (_, mem_bytes) = m
        .host
        .stop_and_commit(&m.id, &meta, false, Duration::from_secs(20))
        .await
        .expect("a write-out whose VMM was killed must not fail");

    assert_eq!(mem_bytes, 12);
    let pause = dir.join(PAUSE_DIR);
    assert_eq!(std::fs::read(pause.join("mem")).unwrap(), b"guest memory");
    assert!(!next.exists(), "pause.next was not committed");
    let after = m.host.machine(&m.id).unwrap();
    assert_eq!(after.state, RunState::Paused);
    assert!(after.on_disk, "the machine is not marked on disk");
    assert_eq!(after.pid, 0);
    assert!(t.elapsed() >= Duration::from_secs(1), "committed before the VMM was gone");
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// A VMM that outlasts the wait is still not a reason to discard: the snapshot is the only
/// copy once the kill is sent.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_killed_vmm_that_outlasts_the_wait_still_keeps_its_snapshot() {
    let m = fake_machine("outlast", RunState::Running, &[], 0).await;
    let dir = m.host.machine_dir(&m.id);
    let pid = lingering_vmm(&m.host.api_sock(&dir), 3).await;
    m.host.lock_state().machines.get_mut(&m.id).unwrap().pid = pid;
    let next = dir.join(PAUSE_NEXT_DIR);
    std::fs::create_dir_all(&next).unwrap();
    std::fs::write(next.join("mem"), b"guest memory").unwrap();
    std::fs::write(next.join(diskstate::COMPLETE), b"").unwrap();
    let meta = m.host.machine(&m.id).unwrap();

    m.host.stop_and_commit(&m.id, &meta, true, Duration::from_millis(200)).await.unwrap();

    assert_eq!(std::fs::read(dir.join(PAUSE_DIR).join("mem")).unwrap(), b"guest memory");
    let after = m.host.machine(&m.id).unwrap();
    assert!(after.on_disk);
    assert_eq!(after.state, RunState::Paused);
    // A VMM the write-out ended is not a crash: the reaper finds nothing to mark.
    m.host.reap_children();
    assert!(m.host.machine(&m.id).unwrap().lost.is_none());
    std::fs::remove_dir_all(&m.root).unwrap();
}

/// No kill sent (the API socket is served by a pid that is not the machine's): the machine is
/// intact in memory, so the write-out fails and leaves it there.
#[tokio::test]
async fn a_vmm_that_was_not_killed_stays_in_memory() {
    let m = fake_machine("nokill", RunState::Paused, &[], 0).await;
    let dir = m.host.machine_dir(&m.id);
    let next = dir.join(PAUSE_NEXT_DIR);
    std::fs::create_dir_all(&next).unwrap();
    std::fs::write(next.join("mem"), b"guest memory").unwrap();
    std::fs::write(next.join(diskstate::COMPLETE), b"").unwrap();
    let meta = m.host.machine(&m.id).unwrap();

    let err =
        m.host.stop_and_commit(&m.id, &meta, false, Duration::from_millis(200)).await.unwrap_err();

    assert!(err.to_string().contains("left it in memory"), "{err}");
    assert!(!next.exists());
    assert!(!dir.join(PAUSE_DIR).exists());
    let after = m.host.machine(&m.id).unwrap();
    assert!(!after.on_disk);
    assert_eq!(after.pid, 1);
    std::fs::remove_dir_all(&m.root).unwrap();
}
