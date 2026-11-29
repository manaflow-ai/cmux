//! `carrier supervise-hub` with a shell stand-in for `carrier serve`: many
//! sessions' supervisors in one process, each line routed by its session.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{Value, json};

use super::super::supervise::ServeTask;
use super::*;

const LINE_WAIT: Duration = Duration::from_secs(20);

/// A stand-in serve: says ready on its socket, then waits for its stdin to end.
const READY: &str =
    r#"printf '{"ok":true,"socket":"%s","route":"carrier"}\n' "$1" >&2; cat >/dev/null"#;

fn scratch(name: &str) -> PathBuf {
    // Short: a Unix socket path must fit its address.
    let dir = PathBuf::from("/tmp").join(format!("cmux-hub-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn machine(n: usize) -> String {
    format!("vm_{n:020}")
}

fn socket(dir: &Path, n: usize) -> String {
    dir.join(format!("s{n}.sock")).to_string_lossy().into_owned()
}

fn stand_in() -> MakeConfig {
    Arc::new(|_machine: &str, socket: &str| Config {
        socket: socket.to_owned(),
        program: PathBuf::from("/bin/sh"),
        args: vec!["-c".to_owned(), READY.to_owned(), "sh".to_owned(), socket.to_owned()],
        lease: PathBuf::from(format!("{socket}.supervise")),
        ready_deadline: Duration::from_secs(10),
        stop_grace: Duration::from_millis(300),
        kill_after: Duration::from_millis(300),
        lease_wait: Duration::from_secs(5),
        token_read_deadline: Duration::from_secs(30),
        refresh_delay: |_| Duration::from_secs(3600),
        check: |_| Ok(()),
        in_process: None,
    })
}

/// The hub's own production config, run in-process ([`Config::serve_here`]:
/// the real [`super::super::serve::in_hub`] core), its child program a path that
/// does not exist, so any spawn of a serve child fails, and its checks and
/// waits as the stand-in's.
fn in_process() -> MakeConfig {
    Arc::new(|machine: &str, socket: &str| Config {
        check: |_| Ok(()),
        ready_deadline: Duration::from_secs(20),
        stop_grace: Duration::from_millis(300),
        kill_after: Duration::from_millis(300),
        ..Config::serve_here(PathBuf::from("/nonexistent/cmux-tui"), machine, socket)
    })
}

/// An in-process serve that says ready and never ends on its own: not at
/// stdin's end, not at its stop signal.
fn deaf() -> MakeConfig {
    Arc::new(|_machine: &str, socket: &str| {
        let ready = super::super::contract::serving_line(socket);
        Config {
            in_process: Some(Arc::new(move |io: super::super::serve::ServeIo| -> ServeTask {
                let ready = ready.clone();
                Box::pin(async move {
                    (io.out)(&ready);
                    let _keep = (io.lines, io.stopped);
                    std::future::pending::<i32>().await
                })
            })),
            ..stand_in()("vm_x", socket)
        }
    })
}

struct Hub {
    app: Option<mpsc::UnboundedSender<String>>,
    lines: mpsc::UnboundedReceiver<String>,
    done: tokio::task::JoinHandle<i32>,
}

impl Hub {
    fn start() -> Self {
        Self::with(stand_in())
    }

    fn with(make: MakeConfig) -> Self {
        let (app, input) = mpsc::unbounded_channel();
        let (sink, lines) = mpsc::unbounded_channel();
        let out: Out = Arc::new(move |line| {
            let _ = sink.send(line);
        });
        let done = tokio::spawn(hub(input, out, make));
        Self { app: Some(app), lines, done }
    }

    fn send(&self, line: Value) {
        if let Some(app) = &self.app {
            let _ = app.send(line.to_string());
        }
    }

    fn to(&self, session: u64, inner: Value) {
        self.send(json!({"to": session, "line": inner.to_string()}));
    }

    async fn next(&mut self) -> Value {
        let line = tokio::time::timeout(LINE_WAIT, self.lines.recv())
            .await
            .expect("a hub line in time")
            .expect("the hub ended early");
        serde_json::from_str(&line).expect("a JSON line")
    }

    /// Answers every token read and collects lines until `done` says enough.
    async fn until(&mut self, done: impl FnMut(&Value) -> bool) {
        self.until_with(json!({"CMUX_CLOUD_ACCESS_TOKEN": "t"}), done).await;
    }

    /// [`Self::until`], each token read answered with `env`.
    async fn until_with(&mut self, env: Value, mut done: impl FnMut(&Value) -> bool) {
        loop {
            let value = self.next().await;
            if let (Some(session), Some(inner)) = (
                value.get("from").and_then(Value::as_u64),
                value.get("line").and_then(Value::as_str),
            ) {
                let inner: Value = serde_json::from_str(inner).expect("an inner JSON line");
                if let Some(read) = inner.get("read_token").and_then(Value::as_u64) {
                    self.to(session, json!({"token": read, "env": env.clone()}));
                }
            }
            if done(&value) {
                return;
            }
        }
    }

    async fn end(mut self) -> i32 {
        self.app = None;
        tokio::time::timeout(LINE_WAIT, self.done).await.expect("the hub exits").expect("joined")
    }
}

/// The resumed socket in a `from` line, with its session.
fn resumed(value: &Value) -> Option<(u64, String)> {
    let session = value.get("from")?.as_u64()?;
    let inner: Value = serde_json::from_str(value.get("line")?.as_str()?).ok()?;
    inner.get("resume")?;
    Some((session, inner.get("socket")?.as_str()?.to_owned()))
}

#[test]
fn lines_parse_and_others_are_skipped() {
    assert_eq!(
        parse_line(r#"{"open":3,"machine":"vm_x","socket":"/s"}"#),
        Some(HubLine::Open { session: 3, machine: "vm_x".into(), socket: "/s".into() })
    );
    assert_eq!(
        parse_line(r#"{"to":3,"line":"{\"park\":true}"}"#),
        Some(HubLine::To { session: 3, line: r#"{"park":true}"#.into() })
    );
    assert_eq!(parse_line(r#"{"close":3}"#), Some(HubLine::Close { session: 3 }));
    for skipped in
        ["", "{}", "nope", r#"{"to":3}"#, r#"{"open":"3"}"#, r#"{"open":1,"machine":"vm"}"#]
    {
        assert_eq!(parse_line(skipped), None, "{skipped}");
    }
}

/// Ninety machines, one process: every session's connect resumes with its
/// own socket, and the end of stdin stops all of them.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ninety_sessions_in_one_hub_each_get_their_own_socket() {
    const N: usize = 90;
    let dir = scratch("ninety");
    let mut hub = Hub::start();
    for n in 0..N {
        let session = n as u64 + 1;
        hub.send(json!({"open": session, "machine": machine(n), "socket": socket(&dir, n)}));
        hub.to(session, json!({"connect": 1, "keep_refusal": false}));
    }
    let mut sockets = HashMap::new();
    hub.until(|value| {
        if let Some((session, path)) = resumed(value) {
            sockets.insert(session, path);
        }
        sockets.len() == N
    })
    .await;
    for n in 0..N {
        assert_eq!(
            sockets[&(n as u64 + 1)],
            socket(&dir, n),
            "session {} got another's socket",
            n + 1
        );
    }
    // Every session stops with the hub's stdin, each said once.
    let (sink_lines, mut exited) = (&mut hub, HashSet::new());
    sink_lines.app = None;
    sink_lines
        .until(|value| {
            if let Some(session) = value.get("exited").and_then(Value::as_u64) {
                assert!(exited.insert(session), "session {session} exited twice");
            }
            exited.len() == N
        })
        .await;
    assert_eq!(hub.end().await, 0);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A close ends only its own session; the others keep serving.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_close_ends_only_its_session() {
    let dir = scratch("close");
    let mut hub = Hub::start();
    for n in 0..2 {
        let session = n as u64 + 1;
        hub.send(json!({"open": session, "machine": machine(n), "socket": socket(&dir, n)}));
        hub.to(session, json!({"connect": 1, "keep_refusal": false}));
    }
    let mut up = 0;
    hub.until(|value| {
        up += usize::from(resumed(value).is_some());
        up == 2
    })
    .await;
    hub.send(json!({"close": 1}));
    hub.until(|value| match value.get("exited").and_then(Value::as_u64) {
        Some(session) => {
            assert_eq!(session, 1, "a close ended another session");
            true
        }
        None => false,
    })
    .await;
    // Session 2 still answers a connect with its socket.
    hub.to(2, json!({"connect": 2, "keep_refusal": false}));
    hub.until(|value| resumed(value).is_some_and(|(session, _)| session == 2)).await;
    assert_eq!(hub.end().await, 0);
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn an_open_carrier_supervise_would_refuse_is_refused() {
    let dir = scratch("refuse");
    let mut hub = Hub::start();
    hub.send(json!({"open": 1, "machine": "not-a-vm", "socket": socket(&dir, 0)}));
    let refused = hub.next().await;
    assert_eq!(refused["refused"], 1, "{refused}");
    hub.send(json!({"open": 2, "machine": machine(0), "socket": "relative.sock"}));
    assert_eq!(hub.next().await["refused"], 2);
    hub.send(json!({"open": 3, "machine": machine(0), "socket": socket(&dir, 0)}));
    hub.send(json!({"open": 3, "machine": machine(1), "socket": socket(&dir, 1)}));
    assert_eq!(hub.next().await["refused"], 3, "a second open of a session is refused");
    assert_eq!(hub.end().await, 0);
    let _ = std::fs::remove_dir_all(&dir);
}

/// This process's live child processes (Linux: every thread's
/// `/proc/self/task/T/children`); None where that cannot be read.
fn children() -> Option<usize> {
    let mut count = 0;
    for task in std::fs::read_dir("/proc/self/task").ok()? {
        let listed = std::fs::read_to_string(task.ok()?.path().join("children")).ok()?;
        count += listed.split_whitespace().count();
    }
    Some(count)
}

/// Ninety machines and the real serve core in the hub's process: every
/// session resumes with its own socket, which the serve listens on, while no
/// serve child runs (the child program does not exist; on Linux this
/// process has no child at all); the end of stdin stops all ninety, each
/// removing its socket.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ninety_sessions_serve_in_the_hubs_own_process() {
    const N: usize = 90;
    let dir = scratch("here90");
    let state = dir.join("state");
    let env = json!({
        "CMUX_CLOUD_ACCESS_TOKEN": "t",
        "CMUX_CLOUD_API_URL": "https://cloud.example",
        "CMUX_TUI_STATE_DIR": state.to_string_lossy(),
    });
    let before = children();
    let mut hub = Hub::with(in_process());
    for n in 0..N {
        let session = n as u64 + 1;
        hub.send(json!({"open": session, "machine": machine(n), "socket": socket(&dir, n)}));
        hub.to(session, json!({"connect": 1, "keep_refusal": false}));
    }
    let mut sockets = HashMap::new();
    hub.until_with(env.clone(), |value| {
        if let Some((session, path)) = resumed(value) {
            sockets.insert(session, path);
        }
        assert!(!value.to_string().contains("did not start"), "a serve child was spawned: {value}");
        sockets.len() == N
    })
    .await;
    for n in 0..N {
        assert_eq!(sockets[&(n as u64 + 1)], socket(&dir, n), "session {} crossed", n + 1);
        // The serve core itself bound it (no connection: that would dial).
        let bound = std::fs::symlink_metadata(socket(&dir, n)).map(|meta| {
            use std::os::unix::fs::FileTypeExt as _;
            meta.file_type().is_socket()
        });
        assert!(matches!(bound, Ok(true)), "session {} bound no socket: {bound:?}", n + 1);
    }
    if let (Some(before), Some(now)) = (before, children()) {
        assert!(now <= before, "serve children: {before} before the hub, {now} with 90 sessions");
    }
    let mut exited = HashSet::new();
    hub.app = None;
    hub.until_with(env, |value| {
        if let Some(session) = value.get("exited").and_then(Value::as_u64) {
            assert!(exited.insert(session), "session {session} exited twice");
        }
        exited.len() == N
    })
    .await;
    assert_eq!(hub.end().await, 0);
    for n in 0..N {
        assert!(!Path::new(&socket(&dir, n)).exists(), "session {}'s socket stayed", n + 1);
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// An in-process serve that ignores its stop is aborted at the child's
/// SIGKILL time, and exits as a killed child does: code 137.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_in_process_serve_that_ignores_its_stop_is_aborted() {
    let dir = scratch("deaf");
    let mut hub = Hub::with(deaf());
    hub.send(json!({"open": 1, "machine": machine(0), "socket": socket(&dir, 0)}));
    hub.to(1, json!({"connect": 1, "keep_refusal": false}));
    hub.until(|value| resumed(value).is_some()).await;
    hub.send(json!({"close": 1}));
    let mut killed = false;
    hub.until(|value| {
        let line = value.get("line").and_then(Value::as_str).unwrap_or_default();
        killed |= line.contains("exited with code 137");
        value.get("exited").is_some()
    })
    .await;
    assert!(killed, "the serve task was not aborted as SIGKILL");
    assert_eq!(hub.end().await, 0);
    let _ = std::fs::remove_dir_all(&dir);
}
