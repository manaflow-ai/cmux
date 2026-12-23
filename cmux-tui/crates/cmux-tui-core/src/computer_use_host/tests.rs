//! The supervisor with an in-process worker (the real control channel and
//! agent socket, the fake desktop).

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::sync::atomic::AtomicUsize;
use std::sync::mpsc;

use cmux_computer_use::desktop::fake::FakeDesktop;
use cmux_computer_use::worker::{self, Platform};

use super::*;

fn fake() -> Result<Platform, String> {
    Ok(Platform {
        desktop: Arc::new(FakeDesktop::standard()),
        cursor: Arc::new(cmux_computer_use::cursor::NoCursor),
        takeover: Arc::new(cmux_computer_use::engine::NoTakeover),
        iphone_mirroring: None,
        iphone_bluetooth: None,
        iphone_capture: None,
    })
}

#[derive(Default)]
struct InProcess {
    launches: AtomicUsize,
    refuse: Option<String>,
    /// Pause a launch until the test has changed policy.
    launch_gate: Option<(mpsc::SyncSender<()>, Mutex<mpsc::Receiver<()>>)>,
    /// The executable its workers watch (None: the test binary, never replaced).
    executable: Option<PathBuf>,
    /// Where its workers draw the agent cursor (None: no cursor).
    cursor: Option<Arc<dyn cmux_computer_use::cursor::CursorSink>>,
    /// Its workers' iPhone Mirroring (None: a machine without one).
    mirroring: Option<Arc<dyn cmux_computer_use::iphone_mirroring::Backend>>,
    /// Its workers' Bluetooth keyboard and pointer (None: a machine without one).
    bluetooth: Option<Arc<dyn cmux_computer_use::iphone_bluetooth::Backend>>,
}

impl Launcher for InProcess {
    fn launch(&self, _log: &Path) -> Result<WorkerProcess, String> {
        if let Some((entered, release)) = &self.launch_gate {
            entered.send(()).map_err(|e| e.to_string())?;
            lock(release).recv_timeout(Duration::from_secs(10)).map_err(|e| e.to_string())?;
        }
        if let Some(reason) = &self.refuse {
            return Err(reason.clone());
        }
        self.launches.fetch_add(1, Ordering::SeqCst);
        let (in_r, in_w) = std::io::pipe().map_err(|e| e.to_string())?;
        let (out_r, out_w) = std::io::pipe().map_err(|e| e.to_string())?;
        let executable = self.executable.clone();
        let cursor = self.cursor.clone();
        let mirroring = self.mirroring.clone();
        let bluetooth = self.bluetooth.clone();
        let platform = move || {
            let mut platform = fake()?;
            if let Some(cursor) = cursor {
                platform.cursor = cursor;
            }
            platform.iphone_mirroring = mirroring;
            platform.iphone_bluetooth = bluetooth;
            Ok(platform)
        };
        let worker = std::thread::spawn(move || {
            let wait = Duration::from_secs(10);
            worker::run_watching(BufReader::new(in_r), out_w, platform, wait, executable)
        });
        Ok(WorkerProcess {
            input: Box::new(in_w),
            output: Box::new(out_r),
            reap: Box::new(move || {
                let _ = worker.join();
            }),
        })
    }
}

struct Fixture {
    host: ComputerUseHost,
    launcher: Arc<InProcess>,
    dir: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        Inner::stop(&self.host.inner);
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn fixture(tag: &str, mode: Mode, launcher: InProcess) -> Fixture {
    let dir = PathBuf::from(format!("/tmp/cuh{tag}{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let paths = Paths {
        endpoint: dir.join("r").join("cu.sock").display().to_string(),
        state: dir.join("state"),
        log: dir.join("worker.log"),
    };
    let host = ComputerUseHost::default();
    let launcher = Arc::new(launcher);
    let config = PolicyConfig { mode, ..PolicyConfig::default() };
    host.configure(paths, launcher.clone(), "box".into(), config, config::Source::Settings);
    Fixture { host, launcher, dir }
}

fn agent(endpoint: &Value) -> (UnixStream, BufReader<UnixStream>) {
    let stream = UnixStream::connect(endpoint["socket"].as_str().unwrap()).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut writer = stream;
    writeln!(writer, "{}", json!({"secret": endpoint["secret"]})).unwrap();
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    assert!(line.contains("\"ok\":true"), "{line}");
    (writer, reader)
}

fn recv(reader: &mut BufReader<UnixStream>) -> Value {
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    serde_json::from_str(&line).unwrap()
}

/// Waits (bounded) until the phase satisfies `done`.
fn wait_phase(host: &ComputerUseHost, done: impl Fn(&Phase) -> bool) {
    let guard = lock(&host.inner.phase);
    let (guard, timeout) = host
        .inner
        .changed
        .wait_timeout_while(guard, Duration::from_secs(10), |phase| !done(phase))
        .unwrap();
    assert!(!timeout.timed_out(), "phase stayed {:?}", *guard);
}

#[test]
fn endpoint_starts_the_worker_once_and_agents_reach_it() {
    let f = fixture("start", Mode::FullAccess, InProcess::default());
    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(endpoint["state"], "ready", "{endpoint}");
    assert_eq!(endpoint["secret"].as_str().unwrap().len(), 64);
    let again = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(again, endpoint);
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
    let (mut w, mut r) = agent(&endpoint);
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    assert_eq!(f.host.status()["state"], "ready");
}

/// The cursor events a worker drew.
#[derive(Default)]
struct Drawn(Mutex<Vec<cmux_computer_use::cursor::CursorEvent>>);

impl cmux_computer_use::cursor::CursorSink for Drawn {
    fn show(&self, event: cmux_computer_use::cursor::CursorEvent) {
        lock(&self.0).push(event);
    }
}

impl Drawn {
    fn hides(&self) -> Vec<String> {
        lock(&self.0)
            .iter()
            .filter_map(|event| match event {
                cmux_computer_use::cursor::CursorEvent::Hide { session } => Some(session.clone()),
                _ => None,
            })
            .collect()
    }
}

// #65900: a Release or NIGHTLY worker (the helper's) never heard an agent's turn end, so
// its cursor stayed on screen after the agent was done.
#[test]
fn a_turn_end_hides_the_cursor_of_the_running_worker_and_never_starts_one() {
    let drawn = Arc::new(Drawn::default());
    let launcher = InProcess { cursor: Some(drawn.clone()), ..InProcess::default() };
    let f = fixture("turnend", Mode::FullAccess, launcher);
    // No worker runs: a turn end starts none.
    assert_eq!(f.host.turn_ended("s", false).unwrap(), json!({"ended": []}));
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 0);

    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    let (mut w, mut r) = agent(&endpoint);
    // A click at a point glides the cursor there (a click by element is a background
    // accessibility action that draws none); the screenshot gives the point its geometry.
    let calls = [
        ("screenshot", json!({"window_id": "1"})),
        ("click", json!({"window_id": "1", "x": 10, "y": 100})),
    ];
    for (id, (name, arguments)) in calls.into_iter().enumerate() {
        writeln!(
            w,
            "{}",
            json!({"id": id, "method": "tools/call", "name": name, "session": "terminal:T1:42",
            "arguments": arguments, "call_id": format!("c{id}")})
        )
        .unwrap();
        assert_eq!(recv(&mut r)["result"]["is_error"], false, "{name}");
    }
    let moved = lock(&drawn.0)
        .iter()
        .any(|e| matches!(e, cmux_computer_use::cursor::CursorEvent::Move { .. }));
    assert!(moved, "the click drew the cursor: {:?}", lock(&drawn.0));
    assert!(drawn.hides().is_empty());

    // The terminal's agent turn ended (the daemon's prefix form): its cursor hides.
    let ended = f.host.turn_ended("terminal:T1:", true).unwrap();
    assert_eq!(ended, json!({"ended": ["terminal:T1:42"]}));
    assert_eq!(drawn.hides(), vec!["terminal:T1:42".to_string()]);
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
}

#[test]
fn a_crashed_worker_restarts_with_a_new_secret_and_keeps_grants() {
    let f = fixture("crash", Mode::FullAccess, InProcess::default());
    let first = f.host.endpoint(ENDPOINT_WAIT);
    f.host.edit_approvals("never", "com.example.Never").unwrap();
    // The worker goes away under the agent (its control channel ends).
    lock(&f.host.inner.link).clone().unwrap().close();
    let old = first["secret"].as_str().unwrap().to_string();
    wait_phase(&f.host, |p| matches!(p, Phase::Ready { secret, .. } if *secret != old));
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 2);
    let list = f.host.list_approvals().unwrap();
    assert_eq!(list["saved"]["never"], json!(["com.example.Never"]), "{list}");
    let second = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(second["socket"], first["socket"]);
    agent(&second);
}

#[test]
fn off_stops_the_worker_and_answers_off() {
    let f = fixture("off", Mode::FullAccess, InProcess::default());
    assert_eq!(f.host.endpoint(ENDPOINT_WAIT)["state"], "ready");
    f.host.set_config(
        PolicyConfig { mode: Mode::Off, ..PolicyConfig::default() },
        config::Source::Settings,
    );
    assert_eq!(f.host.endpoint(ENDPOINT_WAIT)["state"], "off");
    assert!(lock(&f.host.inner.link).is_none());
    // On again: a new worker.
    f.host.set_config(PolicyConfig::default(), config::Source::Settings);
    assert_eq!(f.host.endpoint(ENDPOINT_WAIT)["state"], "ready");
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 2);
}

/// Pause the actual launch before its worker receives any configuration.
struct PausedLaunch {
    inner: Arc<InProcess>,
    entered: mpsc::SyncSender<()>,
    release: Mutex<mpsc::Receiver<()>>,
}

impl Launcher for PausedLaunch {
    fn launch(&self, log: &Path) -> Result<WorkerProcess, String> {
        self.entered.send(()).map_err(|error| error.to_string())?;
        lock(&self.release)
            .recv_timeout(Duration::from_secs(10))
            .map_err(|error| error.to_string())?;
        self.inner.launch(log)
    }
}

fn pause_launch(f: &Fixture) -> (mpsc::SyncSender<()>, std::thread::JoinHandle<()>) {
    let (entered_tx, entered_rx) = mpsc::sync_channel(1);
    let (release_tx, release_rx) = mpsc::sync_channel(1);
    lock(&f.host.inner.setup).as_mut().unwrap().launcher = Arc::new(PausedLaunch {
        inner: f.launcher.clone(),
        entered: entered_tx,
        release: Mutex::new(release_rx),
    });
    let inner = Arc::clone(&f.host.inner);
    let starting = std::thread::spawn(move || Inner::ensure(&inner));
    entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();
    (release_tx, starting)
}

#[test]
fn a_worker_finishing_launch_after_off_is_never_configured() {
    let f = fixture("offlaunch", Mode::FullAccess, InProcess::default());
    let (release, starting) = pause_launch(&f);
    f.host.set_config(
        PolicyConfig { mode: Mode::Off, ..PolicyConfig::default() },
        config::Source::Settings,
    );
    release.send(()).unwrap();
    starting.join().unwrap();
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
    assert!(lock(&f.host.inner.link).is_none());
    assert!(!f.dir.join("state").exists(), "the worker opened its state");
    assert_eq!(f.host.endpoint(Duration::ZERO)["state"], "off");
    assert_eq!(f.host.status()["state"], "idle");
}

#[test]
fn a_worker_finishing_launch_uses_the_current_restricted_policy() {
    let f = fixture("policylaunch", Mode::FullAccess, InProcess::default());
    let (release, starting) = pause_launch(&f);
    f.host.set_config(
        PolicyConfig { mode: Mode::LookOnly, ..PolicyConfig::default() },
        config::Source::Settings,
    );
    release.send(()).unwrap();
    starting.join().unwrap();

    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(endpoint["state"], "ready", "{endpoint}");
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
    let (mut w, mut r) = agent(&endpoint);
    writeln!(w, "{}", json!({"id": 1, "method": "status"})).unwrap();
    assert_eq!(recv(&mut r)["result"]["body"]["mode"], "lookOnly");
}

#[test]
fn turning_off_during_startup_wakes_endpoint_waiters_with_off() {
    let (entered_tx, entered_rx) = mpsc::sync_channel(1);
    let (release_tx, release_rx) = mpsc::sync_channel(1);
    // The fixture never opens a desktop or starts a worker: the launch
    // returns an error after the test releases it.
    let launcher = InProcess {
        refuse: Some("fixture launch interrupted".into()),
        launch_gate: Some((entered_tx, Mutex::new(release_rx))),
        ..InProcess::default()
    };
    let f = fixture("offstart", Mode::FullAccess, launcher);
    let (answer_tx, answer_rx) = mpsc::sync_channel(1);
    let host = f.host.clone();
    let waiter = std::thread::spawn(move || {
        let _ = answer_tx.send(host.endpoint(Duration::from_secs(10)));
    });
    entered_rx.recv_timeout(Duration::from_secs(10)).unwrap();

    // The initial endpoint policy check has completed. Keep the launch
    // paused until the endpoint caller answers or the watchdog fires.
    f.host.set_config(
        PolicyConfig { mode: Mode::Off, ..PolicyConfig::default() },
        config::Source::Settings,
    );
    let answer = answer_rx.recv_timeout(Duration::from_secs(2));
    release_tx.send(()).unwrap();
    waiter.join().unwrap();
    let answer = answer.expect("endpoint did not wake when Computer Use was turned off");
    assert_eq!(answer["state"], "off", "{answer}");
    // Let the deliberately interrupted launch finish before fixture cleanup.
    // Its final phase is independent of the endpoint's off response.
    drop(lock(&f.host.inner.starting));
    assert!(lock(&f.host.inner.link).is_none());
}

#[test]
fn no_desktop_is_unavailable_with_the_reason() {
    let launcher =
        InProcess { refuse: Some("no graphical session here".into()), ..InProcess::default() };
    let f = fixture("nodisp", Mode::FullAccess, launcher);
    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(endpoint, json!({"state": "unavailable", "reason": "no graphical session here"}));
}

#[test]
fn questions_go_to_the_app_and_its_answer_back_to_the_worker() {
    let f = fixture("ask", Mode::AskEveryTime, InProcess::default());
    let (tx, rx) = mpsc::channel::<u64>();
    let tx = Mutex::new(tx);
    f.host.set_router(Arc::new(move |ask: &PendingAsk| {
        tx.lock().unwrap().send(ask.id).unwrap();
        true
    }));
    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    let (mut w, mut r) = agent(&endpoint);
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "label": "Codex", "arguments": {"window_id": "1", "element_id": "e1"}})
    )
    .unwrap();
    let id = rx.recv_timeout(Duration::from_secs(10)).unwrap();
    let pending = f.host.pending();
    assert_eq!(pending[0]["question"]["app"]["id"], "com.apple.Safari", "{pending:?}");
    assert_eq!(pending[0]["question"]["agent"], "Codex");
    f.host.answer(id, "allow_once").unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    assert!(f.host.answer(id, "allow_once").is_err());
    // No app to ask: refused at once.
    f.host.set_router(Arc::new(|_: &PendingAsk| false));
    writeln!(
        w,
        "{}",
        json!({"id": 2, "method": "tools/call", "name": "click", "session": "s2",
        "arguments": {"window_id": "1", "element_id": "e1"}})
    )
    .unwrap();
    let refused = recv(&mut r);
    assert_eq!(refused["result"]["is_error"], true, "{refused}");
    assert!(f.host.pending().is_empty());
}

#[test]
fn approval_answer_reports_a_disconnected_control_link() {
    let host = ComputerUseHost::default();
    // The generation is still current, but its control input has closed.
    // Keep the link published to exercise the send failure deterministically.
    let link = Arc::new(Link {
        generation: 1,
        input: Mutex::new(None),
        started: Instant::now(),
        secret: String::new(),
        pid: Mutex::new(None),
        exited: Mutex::new(false),
        exit: Condvar::new(),
        replaced: AtomicBool::new(false),
        controls: Mutex::new(None),
    });
    *lock(&host.inner.link) = Some(link);
    lock(&host.inner.asks).insert(
        1,
        PendingAsk {
            id: 1,
            question: json!({}),
            generation: 1,
            worker_id: 1,
            asked: Instant::now(),
        },
    );

    let error = host.answer(1, "deny").unwrap_err();
    assert!(error.contains("disconnected"), "{error}");
    assert!(host.pending().is_empty());
    assert!(host.answer(1, "deny").is_err());
}

#[test]
fn a_new_policy_reaches_the_running_worker() {
    let f = fixture("cfg", Mode::FullAccess, InProcess::default());
    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    f.host.set_config(
        PolicyConfig { mode: Mode::LookOnly, ..PolicyConfig::default() },
        config::Source::App,
    );
    // A control round trip: the worker applied the config line before it.
    f.host.list_approvals().unwrap();
    let (mut w, mut r) = agent(&endpoint);
    writeln!(w, "{}", json!({"id": 1, "method": "status"})).unwrap();
    assert_eq!(recv(&mut r)["result"]["body"]["mode"], "lookOnly");
    assert_eq!(f.host.status()["config_source"], "app");
}

/// `cmux agent restart-computer-use-helper` on a Mac with no cmux Remote (NIGHTLY, 2026-11-22):
/// the restart reached no worker, and the old one kept its stale grant answers until someone
/// killed it. Now the daemon's own worker stops, is waited for, and a new one serves.
#[test]
fn restart_replaces_the_running_worker() {
    let f = fixture("restart", Mode::FullAccess, InProcess::default());
    let first = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(first["state"], "ready", "{first}");
    let old = lock(&f.host.inner.link).clone().unwrap();
    let answer = f.host.restart(ENDPOINT_WAIT);
    assert_eq!(answer["restarted"], true, "{answer}");
    assert_eq!(answer["state"], "ready", "{answer}");
    assert_eq!(answer["previous"]["exited"], true, "{answer}");
    assert_eq!(answer["previous"]["killed"], false, "{answer}");
    assert!(answer.get("secret").is_none(), "{answer}");
    assert!(*lock(&old.exited));
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 2);
    // The new worker serves with a new secret.
    let second = f.host.endpoint(ENDPOINT_WAIT);
    assert_ne!(second["secret"], first["secret"]);
    agent(&second);
}

#[test]
fn restart_with_computer_use_off_starts_nothing() {
    let f = fixture("restartoff", Mode::Off, InProcess::default());
    let answer = f.host.restart(ENDPOINT_WAIT);
    assert_eq!(answer["restarted"], false, "{answer}");
    assert_eq!(answer["state"], "off", "{answer}");
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 0);
}

#[test]
fn an_updated_helper_takes_the_next_call_with_no_relaunch() {
    let exe = PathBuf::from(format!("/tmp/cuhexe{}", std::process::id()));
    std::fs::write(&exe, "the old helper").unwrap();
    let launcher = InProcess { executable: Some(exe.clone()), ..InProcess::default() };
    let f = fixture("swap", Mode::FullAccess, launcher);
    let first = f.host.endpoint(ENDPOINT_WAIT);
    assert_eq!(first["state"], "ready", "{first}");
    // A newer build swaps the helper in at its fixed path.
    let next = exe.with_extension("next");
    std::fs::write(&next, "the new helper, longer").unwrap();
    std::fs::rename(&next, &exe).unwrap();
    // The next call reaches the old worker, which closes it unanswered (the bridge retries)...
    let (mut w, mut r) = agent(&first);
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c"})
    )
    .unwrap();
    let mut line = String::new();
    assert_eq!(r.read_line(&mut line).unwrap(), 0, "the old worker answered: {line}");
    // ...and the daemon starts the new executable at once, no backoff, no app relaunch.
    let old = first["secret"].as_str().unwrap().to_string();
    wait_phase(&f.host, |p| matches!(p, Phase::Ready { secret, .. } if *secret != old));
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 2);
    assert!(lock(&f.host.inner.backoff).as_ref().is_none_or(|b| b.attempts() == 0));
    // The retry lands on the new worker and runs.
    let second = f.host.endpoint(ENDPOINT_WAIT);
    let (mut w, mut r) = agent(&second);
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    let _ = std::fs::remove_file(&exe);
}

// #66870: in a build with no cmux Remote (Release, NIGHTLY) the menu bar's Computer Use row
// listed no agent, and its Stop and Show Window failed: the daemon's own worker sent no
// activity, and `computer_use.session` never reached it.
#[test]
fn the_workers_activity_reaches_the_app_and_the_persons_stop_and_show_window_reach_the_worker() {
    let f = fixture("activity", Mode::FullAccess, InProcess::default());
    let (tx, rx) = mpsc::channel::<Value>();
    let tx = Mutex::new(tx);
    f.host.on_activity(Arc::new(move |payload| {
        let _ = lock(&tx).send(payload);
    }));
    // No worker runs: nothing to control, and it starts none.
    let refused = f.host.session_control("stop", "s", "Claude Code").unwrap_err();
    assert_eq!(refused.0, "unavailable");
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 0);

    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    let (mut w, mut r) = agent(&endpoint);
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s", "label": "Claude Code",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    // The first event may come before the call named its app (a look first): the one that names it.
    let until = |what: &str, done: &dyn Fn(&Value) -> bool| loop {
        let event = rx.recv_timeout(Duration::from_secs(10)).unwrap_or_else(|_| panic!("{what}"));
        assert_eq!(event["event"], "computer-use-activity");
        if done(&event) {
            break event;
        }
    };
    let event = until("an activity event with the app", &|e| e["sessions"][0]["app"].is_object());
    let row = &event["sessions"][0];
    assert_eq!(row["session"], "s", "{event}");
    assert_eq!(row["label"], "Claude Code");
    assert_eq!(row["app"]["id"], "com.apple.Safari");
    assert!(row["last_action_ms"].as_i64().is_some());
    assert_eq!(f.host.activity(), event["sessions"]);
    assert_eq!(f.host.status()["activity"], event["sessions"]);

    // Show Window: the agent's last window, raised.
    let raised = f.host.session_control("raise_window", "s", "").unwrap();
    assert_eq!(raised["raised"], true, "{raised}");
    assert_eq!(raised["window"], "1");
    // Stop: answered, the row says stopped, and the agent's next call is refused.
    let stopped = f.host.session_control("stop", "s", "Claude Code").unwrap();
    assert_eq!(stopped["stopped"], true);
    until("the stopped row", &|e| e["sessions"][0]["stopped"] == true);
    writeln!(
        w,
        "{}",
        json!({"id": 2, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c2"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["code"], cmux_computer_use::stop::STOPPED_CODE);
    assert_eq!(f.host.session_control("pause", "s", "").unwrap_err().0, "bad_request");

    // The worker goes away: its rows go with it.
    lock(&f.host.inner.link).clone().unwrap().close();
    until("the rows to clear", &|e| e["sessions"] == json!([]));
}

#[test]
fn revoke_sessions_and_restart_clear_stopped_activity_and_idle_sessions_auto_expire() {
    let f = fixture("activity_clear", Mode::FullAccess, InProcess::default());
    let (tx, rx) = mpsc::channel::<Value>();
    let tx = Mutex::new(tx);
    f.host.on_activity(Arc::new(move |payload| {
        let _ = lock(&tx).send(payload);
    }));
    let until = |what: &str, done: &dyn Fn(&Value) -> bool| loop {
        let event = rx.recv_timeout(Duration::from_secs(10)).unwrap_or_else(|_| panic!("{what}"));
        assert_eq!(event["event"], "computer-use-activity");
        if done(&event) {
            break event;
        }
    };

    // 1. Stop followed by revoke_sessions (Stop Computer Use) clears the stopped session.
    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    let (mut w, mut r) = agent(&endpoint);
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s1", "label": "Claude Code",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c1"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    until("s1 active", &|e| e["sessions"].as_array().is_some_and(|rows| !rows.is_empty()));
    f.host.session_control("stop", "s1", "Claude Code").unwrap();
    until("s1 stopped", &|e| e["sessions"][0]["stopped"] == true);
    f.host.edit_approvals("revoke_sessions", "").unwrap();
    until("revoke_sessions clears s1", &|e| e["sessions"] == json!([]));
    assert_eq!(f.host.activity(), json!([]));

    // 2. Restart clears any listed session even though `restart` takes `link` before closing it.
    writeln!(
        w,
        "{}",
        json!({"id": 2, "method": "tools/call", "name": "click", "session": "s2", "label": "Claude Code",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c2"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    until("s2 active", &|e| e["sessions"][0]["session"] == "s2");
    let restarted = f.host.restart(ENDPOINT_WAIT);
    assert_eq!(restarted["restarted"], true);
    until("restart clears s2", &|e| e["sessions"] == json!([]));

    // 3. An un-ended session auto-expires on its timer without any further activity line.
    f.host.inner.activity_forget_after_ms.store(80, Ordering::Relaxed);
    let endpoint = f.host.endpoint(ENDPOINT_WAIT);
    let (mut w, mut r) = agent(&endpoint);
    writeln!(
        w,
        "{}",
        json!({"id": 3, "method": "tools/call", "name": "click", "session": "s3", "label": "Claude Code",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c3"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    until("s3 active", &|e| e["sessions"][0]["session"] == "s3");
    until("s3 auto-expires", &|e| e["sessions"] == json!([]));
    assert_eq!(f.host.activity(), json!([]));
}

/// A stand-in iPhone Mirroring for the daemon's path: running or not, one window.
struct Mirroring {
    running: bool,
}

impl cmux_computer_use::iphone_mirroring::Backend for Mirroring {
    fn running_pid(&self) -> Option<i32> {
        self.running.then_some(77)
    }
    fn windows(&self) -> Vec<cmux_computer_use::iphone_mirroring::WindowEntry> {
        let frame =
            cmux_computer_use::desktop::Rect { x: 10.0, y: 20.0, width: 300.0, height: 650.0 };
        vec![cmux_computer_use::iphone_mirroring::WindowEntry {
            id: 5,
            pid: 77,
            layer: 0,
            frame,
            on_screen: false,
        }]
    }
    fn ax_main_window(&self, _pid: i32) -> Option<cmux_computer_use::iphone_mirroring::AxWindow> {
        None
    }
    fn screen_capture_granted(&self) -> bool {
        true
    }
    fn accessibility_granted(&self) -> bool {
        true
    }
    fn capture(&self, _window: u32) -> Result<cmux_computer_use::desktop::RawFrame, String> {
        Err("no capture here".into())
    }
    fn post(
        &self,
        _pid: i32,
        _window: u32,
        _event: &cmux_computer_use::iphone_mirroring::Event,
    ) -> Result<(), cmux_computer_use::iphone_mirroring::Failure> {
        Ok(())
    }
    fn press_menu(
        &self,
        _pid: i32,
        _key: &str,
        _modifiers: i64,
    ) -> Result<(), cmux_computer_use::iphone_mirroring::Failure> {
        Ok(())
    }
    fn launch(&self) -> Result<(), String> {
        Ok(())
    }
}

/// iPhone Use's mirroring requests reach the daemon's own worker (a Mac build with no cmux
/// Remote), which starts for them, answers with the window, and refuses with the Swift
/// handler's codes.
#[test]
fn iphone_mirroring_requests_reach_the_workers_mirroring() {
    let running = InProcess {
        mirroring: Some(Arc::new(Mirroring { running: true })),
        ..InProcess::default()
    };
    let f = fixture("mirror", Mode::FullAccess, running);
    let window = f.host.iphone_mirroring(json!({"op": "window"}), IPHONE_MIRRORING_WAIT).unwrap();
    assert_eq!(window["pid"], 77, "{window}");
    assert_eq!(window["window"], 5);
    assert_eq!(window["frame"]["height"], 650.0);
    assert_eq!(window["connected"], false);
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
    let posted = f
        .host
        .iphone_mirroring(
            json!({"op": "perform", "steps": [{"kind": "down", "x": 1, "y": 2}, {"kind": "up", "x": 1, "y": 2}]}),
            IPHONE_MIRRORING_WAIT,
        )
        .unwrap();
    assert_eq!(posted, json!({"posted": 2, "pid": 77}));
    let refused = f
        .host
        .iphone_mirroring(
            json!({"op": "screenshot", "path": "relative.png"}),
            IPHONE_MIRRORING_WAIT,
        )
        .unwrap_err();
    assert_eq!(refused.0, "bad_request");

    let stopped = InProcess {
        mirroring: Some(Arc::new(Mirroring { running: false })),
        ..InProcess::default()
    };
    let f = fixture("mirroff", Mode::FullAccess, stopped);
    let refused =
        f.host.iphone_mirroring(json!({"op": "window"}), IPHONE_MIRRORING_WAIT).unwrap_err();
    assert_eq!(refused, ("mirroring_not_running".into(), "iPhone Mirroring is not running".into()));
    let launched = f.host.iphone_mirroring(json!({"op": "launch"}), IPHONE_MIRRORING_WAIT).unwrap();
    assert_eq!(launched, json!({"launched": true}));
}

/// A worker with no iPhone Mirroring (Linux, Windows) refuses rather than leaving the app waiting;
/// Computer Use off starts no worker for it.
#[test]
fn iphone_mirroring_without_mirroring_or_with_computer_use_off_is_refused() {
    let f = fixture("nomirror", Mode::FullAccess, InProcess::default());
    let refused =
        f.host.iphone_mirroring(json!({"op": "window"}), IPHONE_MIRRORING_WAIT).unwrap_err();
    assert_eq!(refused.0, "failed", "{refused:?}");
    let f = fixture("mirroroff", Mode::Off, InProcess::default());
    let refused =
        f.host.iphone_mirroring(json!({"op": "window"}), IPHONE_MIRRORING_WAIT).unwrap_err();
    assert_eq!(refused.0, "unavailable");
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 0);
}

/// A stand-in Bluetooth HID device for the daemon's path: connected or not; the reports it got.
#[derive(Default)]
struct Bluetooth {
    connected: bool,
    written: std::sync::Mutex<Vec<Vec<u8>>>,
}

impl cmux_computer_use::iphone_bluetooth::Backend for Bluetooth {
    fn start(&self, _record: &[u8]) -> Result<(), cmux_computer_use::iphone_bluetooth::StartError> {
        Ok(())
    }
    fn connect(&self, _address: &str) {}
    fn is_connected(&self) -> bool {
        self.connected
    }
    fn write(&self, report: &[u8]) -> Result<(), cmux_computer_use::iphone_bluetooth::WriteError> {
        if !self.connected {
            return Err(cmux_computer_use::iphone_bluetooth::WriteError::NotConnected);
        }
        self.written.lock().unwrap().push(report.to_vec());
        Ok(())
    }
    fn sleep(&self, _duration: Duration) {}
}

/// iPhone Use's Bluetooth requests reach the daemon's own worker (a Mac build with no cmux
/// Remote), which starts for them, writes the reports, and refuses with the Swift handler's codes.
#[test]
fn iphone_bluetooth_requests_reach_the_workers_hid_device() {
    let device = Arc::new(Bluetooth { connected: true, ..Bluetooth::default() });
    let backend: Arc<dyn cmux_computer_use::iphone_bluetooth::Backend> = device.clone();
    let f = fixture(
        "bt",
        Mode::FullAccess,
        InProcess { bluetooth: Some(backend), ..InProcess::default() },
    );
    let wait = IPHONE_BLUETOOTH_WAIT;
    let started = f.host.iphone_bluetooth(json!({"op": "start", "record": "0a0b"}), wait).unwrap();
    assert_eq!(started, json!({"started": true}));
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 1);
    let connected = f
        .host
        .iphone_bluetooth(json!({"op": "connect", "address": "AA:BB:CC:DD:EE:FF"}), wait)
        .unwrap();
    assert_eq!(connected, json!({"connected": true}));
    let written = f
        .host
        .iphone_bluetooth(
            json!({"op": "write", "steps": [{"report": "a10201", "after_ms": 40}, {"report": "a10200"}]}),
            wait,
        )
        .unwrap();
    assert_eq!(written, json!({"written": 2}));
    assert_eq!(
        *device.written.lock().unwrap(),
        vec![vec![0xA1, 0x02, 0x01], vec![0xA1, 0x02, 0x00]]
    );
    let capture = f
        .host
        .iphone_bluetooth(
            json!({"op": "capture", "udid": "u", "device_name": "iPhone", "path": "/tmp/x.png"}),
            wait,
        )
        .unwrap_err();
    // No capture backend in this worker (off a Mac): refused at once, and the app uses its stills.
    assert_eq!(capture.0, "capture_unavailable");
    let refused =
        f.host.iphone_bluetooth(json!({"op": "connect", "address": "nope"}), wait).unwrap_err();
    assert_eq!(refused.0, "bad_request");

    let off = Arc::new(Bluetooth::default());
    let f = fixture(
        "btoff",
        Mode::FullAccess,
        InProcess { bluetooth: Some(off), ..InProcess::default() },
    );
    let refused = f
        .host
        .iphone_bluetooth(json!({"op": "write", "steps": [{"report": "a1"}]}), wait)
        .unwrap_err();
    assert_eq!(
        refused,
        ("bluetooth_not_connected".into(), "no Bluetooth HID channel to the iPhone is open".into())
    );
}

/// A worker from before iPhone Use (the installed cmux NIGHTLY's helper a DEV build without its own
/// runs): its `ready` line lists no controls and it drops every request line it reads.
struct OlderWorker;

impl Launcher for OlderWorker {
    fn launch(&self, _log: &Path) -> Result<WorkerProcess, String> {
        let (in_r, in_w) = std::io::pipe().map_err(|e| e.to_string())?;
        let (out_r, mut out_w) = std::io::pipe().map_err(|e| e.to_string())?;
        let worker = std::thread::spawn(move || {
            let mut lines = BufReader::new(in_r).lines();
            let _configure = lines.next();
            let _ = writeln!(out_w, "{}", json!({"type": "ready", "pid": 1, "socket": "/nowhere"}));
            for _dropped in lines.map_while(Result::ok) {}
        });
        Ok(WorkerProcess {
            input: Box::new(in_w),
            output: Box::new(out_r),
            reap: Box::new(move || {
                let _ = worker.join();
            }),
        })
    }
}

/// hq (iphone-use-preview2): every phone list and status waited 20 s per phone for an older
/// helper's worker that never answered `iphone-bluetooth`. The request is refused at once, with
/// the code the app's Bluetooth driver turns into "update cmux".
#[test]
fn iphone_requests_to_a_worker_that_does_not_serve_them_are_refused_at_once() {
    let dir = PathBuf::from(format!("/tmp/cuhold{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let paths = Paths {
        endpoint: dir.join("cu.sock").display().to_string(),
        state: dir.join("state"),
        log: dir.join("worker.log"),
    };
    let host = ComputerUseHost::default();
    let config = PolicyConfig { mode: Mode::FullAccess, ..PolicyConfig::default() };
    host.configure(paths, Arc::new(OlderWorker), "box".into(), config, config::Source::Settings);
    for request in [
        json!({"op": "start", "record": "0a0b"}),
        json!({"op": "connect", "address": "AA:BB:CC:DD:EE:FF"}),
    ] {
        let asked = Instant::now();
        let refused = host.iphone_bluetooth(request, IPHONE_BLUETOOTH_WAIT).unwrap_err();
        assert_eq!(refused.0, iphone::OUTDATED, "{refused:?}");
        assert!(asked.elapsed() < Duration::from_secs(5), "waited {:?}", asked.elapsed());
    }
    let refused =
        host.iphone_mirroring(json!({"op": "window"}), IPHONE_MIRRORING_WAIT).unwrap_err();
    assert_eq!(refused.0, iphone::OUTDATED, "{refused:?}");
    Inner::stop(&host.inner);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A worker with no Bluetooth HID device (Linux, Windows) refuses as Bluetooth unavailable rather
/// than leaving the app waiting; Computer Use off starts no worker for it.
#[test]
fn iphone_bluetooth_without_a_device_or_with_computer_use_off_is_refused() {
    let f = fixture("nobt", Mode::FullAccess, InProcess::default());
    let refused = f
        .host
        .iphone_bluetooth(json!({"op": "start", "record": "01"}), IPHONE_BLUETOOTH_WAIT)
        .unwrap_err();
    assert_eq!(refused.0, "bluetooth_unavailable", "{refused:?}");
    let f = fixture("btoff2", Mode::Off, InProcess::default());
    let refused = f
        .host
        .iphone_bluetooth(json!({"op": "start", "record": "01"}), IPHONE_BLUETOOTH_WAIT)
        .unwrap_err();
    assert_eq!(refused.0, "unavailable");
    assert_eq!(f.launcher.launches.load(Ordering::SeqCst), 0);
}
