//! The control channel in-process (pipes for stdin and stdout), with the
//! fake desktop and the real agent socket.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::time::Duration;

use serde_json::{Value, json};

use super::*;
use crate::desktop::fake::FakeDesktop;

fn fake() -> Result<Platform, String> {
    Ok(Platform {
        desktop: Arc::new(FakeDesktop::standard()),
        cursor: Arc::new(NoCursor),
        takeover: Arc::new(NoTakeover),
        iphone_mirroring: None,
        iphone_bluetooth: None,
        iphone_capture: None,
    })
}

struct Harness {
    stdin: Option<std::io::PipeWriter>,
    stdout: BufReader<std::io::PipeReader>,
    worker: std::thread::JoinHandle<i32>,
    dir: PathBuf,
    /// The `activity` lines read so far, set aside by [`Harness::recv`].
    activity: Vec<Value>,
}

impl Harness {
    fn start(tag: &str, platform: fn() -> Result<Platform, String>, timeout: Duration) -> Self {
        Self::start_watching(tag, platform, timeout, None)
    }
    fn start_watching(
        tag: &str,
        platform: fn() -> Result<Platform, String>,
        timeout: Duration,
        executable: Option<PathBuf>,
    ) -> Self {
        let (in_r, in_w) = std::io::pipe().unwrap();
        let (out_r, out_w) = std::io::pipe().unwrap();
        let worker = std::thread::spawn(move || {
            run_watching(BufReader::new(in_r), out_w, platform, timeout, executable)
        });
        let dir = PathBuf::from(format!("/tmp/cuw{tag}{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        Self { stdin: Some(in_w), stdout: BufReader::new(out_r), worker, dir, activity: Vec::new() }
    }
    fn socket(&self) -> PathBuf {
        self.dir.join("r").join("cu.sock")
    }
    fn send(&mut self, v: Value) {
        writeln!(self.stdin.as_mut().unwrap(), "{v}").unwrap();
    }
    /// The next line that is not `activity` (those go to [`Harness::activity`]).
    fn recv(&mut self) -> Value {
        loop {
            let line = self.recv_any();
            if line["type"] != "activity" {
                return line;
            }
            self.activity.push(line);
        }
    }
    fn recv_any(&mut self) -> Value {
        let mut line = String::new();
        self.stdout.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap_or(Value::Null)
    }
    /// The next `activity` line (one set aside first).
    fn recv_activity(&mut self) -> Value {
        if !self.activity.is_empty() {
            return self.activity.remove(0);
        }
        loop {
            let line = self.recv_any();
            if line["type"] == "activity" {
                return line;
            }
            assert!(!line.is_null(), "the worker's output ended");
        }
    }
    fn configure(&mut self, config: Value) -> Value {
        let socket = self.socket();
        let state = self.dir.join("state");
        self.send(json!({
            "type": "configure", "config": config, "socket": socket, "secret": wire::hex(&[3; 32]),
            "state_dir": state, "machine": "test-box",
        }));
        self.recv()
    }
    fn finish(mut self) -> i32 {
        drop(self.stdin.take());
        let code = self.worker.join().unwrap();
        let _ = std::fs::remove_dir_all(&self.dir);
        code
    }
}

fn agent(socket: &PathBuf) -> (UnixStream, BufReader<UnixStream>) {
    let stream = UnixStream::connect(socket).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut reader = BufReader::new(stream.try_clone().unwrap());
    let mut writer = stream;
    writeln!(writer, "{}", json!({"secret": wire::hex(&[3; 32])})).unwrap();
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

#[test]
fn configure_ready_ask_answer_and_exit_on_stdin_close() {
    let mut h = Harness::start("ask", fake, ASK_TIMEOUT);
    let ready = h.configure(json!({"mode": "askEveryTime"}));
    assert_eq!(ready["type"], "ready", "{ready}");
    assert_eq!(ready["pid"], std::process::id());
    // The daemon refuses at once a request line this worker would drop: the list must name both
    // iPhone Use lines (an older helper's `ready` has none, so its daemon never waits 20 s on one).
    let controls = ready["controls"].as_array().expect("ready lists its controls");
    for kind in ["iphone-bluetooth", "iphone-mirroring", "session", "approvals"] {
        assert!(controls.iter().any(|c| c == kind), "{kind} missing from {ready}");
    }
    let (mut w, mut r) = agent(&h.socket());
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c1"})
    )
    .unwrap();
    let ask = h.recv();
    assert_eq!(ask["type"], "ask", "{ask}");
    assert_eq!(ask["question"]["app"]["id"], "com.apple.Safari");
    h.send(json!({"type": "answer", "id": ask["id"], "answer": "allow_once"}));
    let done = recv(&mut r);
    assert_eq!(done["result"]["is_error"], false, "{done}");
    // Lowering the mode applies at once.
    h.send(json!({"type": "config", "config": {"mode": "lookOnly"}}));
    writeln!(
        w,
        "{}",
        json!({"id": 2, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c2"})
    )
    .unwrap();
    assert_eq!(recv(&mut r)["result"]["code"], "look_only");
    // Saved approvals through the control channel.
    h.send(json!({"type": "approvals", "action": "never", "app_id": "com.apple.Safari"}));
    h.send(json!({"type": "approvals", "action": "list", "id": 5}));
    let list = h.recv();
    assert_eq!(
        list,
        json!({"type": "approvals", "id": 5, "saved": {"always": [], "never": ["com.apple.Safari"]}})
    );
    let socket = h.socket();
    let state = h.dir.join("state");
    assert!(state.join("approvals.json").exists());
    assert_eq!(h.finish(), EXIT_OK);
    assert!(!socket.exists());
    let _ = state;
}

#[test]
fn an_unanswered_question_is_unavailable() {
    let mut h = Harness::start("timeout", fake, Duration::from_millis(50));
    assert_eq!(h.configure(json!({"mode": "askEveryTime"}))["type"], "ready");
    let (mut w, mut r) = agent(&h.socket());
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}})
    )
    .unwrap();
    assert_eq!(h.recv()["type"], "ask");
    let done = recv(&mut r);
    assert_eq!(done["result"]["is_error"], true, "{done}");
    assert_eq!(h.finish(), EXIT_OK);
}

#[test]
fn no_desktop_and_a_bad_configure_are_reported() {
    let mut h = Harness::start("nodesk", || Err("no display".into()), ASK_TIMEOUT);
    assert_eq!(h.configure(json!(null)), json!({"type": "unavailable", "reason": "no display"}));
    assert_eq!(h.finish(), EXIT_UNAVAILABLE);
    let mut h = Harness::start("bad", fake, ASK_TIMEOUT);
    h.send(json!({"type": "configure", "socket": "/tmp/x.sock", "secret": "ab"}));
    assert_eq!(h.recv()["type"], "error");
    assert_eq!(h.finish(), EXIT_BAD_CONFIGURE);
}

#[test]
fn the_persons_stop_reaches_the_agent_through_the_socket_and_resume_undoes_it() {
    let mut h = Harness::start("stop", fake, ASK_TIMEOUT);
    assert_eq!(h.configure(json!({"mode": "fullAccess"}))["type"], "ready");
    let (mut w, mut r) = agent(&h.socket());
    h.send(json!({"type": "session", "action": "stop", "session": "s", "label": "Claude"}));
    // Control lines run in order: the list's answer means the stop is in.
    h.send(json!({"type": "approvals", "action": "list", "id": 1}));
    assert_eq!(h.recv()["id"], 1);
    let click = |w: &mut UnixStream, id: u64| {
        writeln!(
            w,
            "{}",
            json!({"id": id, "method": "tools/call", "name": "click", "session": "s",
            "arguments": {"window_id": "1", "element_id": "e1", "observe": false},
            "call_id": format!("c{id}")})
        )
        .unwrap();
    };
    click(&mut w, 2);
    let done = recv(&mut r);
    assert_eq!(done["result"]["is_error"], true, "{done}");
    assert_eq!(done["result"]["code"], crate::stop::STOPPED_CODE);
    assert_eq!(done["result"]["body"]["error"], crate::stop::STOPPED_MESSAGE);
    h.send(json!({"type": "session", "action": "resume", "session": "s"}));
    h.send(json!({"type": "approvals", "action": "list", "id": 3}));
    assert_eq!(h.recv()["id"], 3);
    click(&mut w, 4);
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    assert_eq!(h.finish(), EXIT_OK);
}

#[test]
fn a_replaced_helper_finishes_the_call_in_flight_then_hands_the_next_one_over() {
    let exe = PathBuf::from(format!("/tmp/cuwexe{}", std::process::id()));
    std::fs::write(&exe, "the old helper").unwrap();
    let mut h = Harness::start_watching("swap", fake, ASK_TIMEOUT, Some(exe.clone()));
    assert_eq!(h.configure(json!({"mode": "askEveryTime"}))["type"], "ready");
    // A call in flight: it waits on the person's answer.
    let (mut w, mut r) = agent(&h.socket());
    writeln!(
        w,
        "{}",
        json!({"id": 1, "method": "tools/call", "name": "click", "session": "s",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c1"})
    )
    .unwrap();
    let ask = h.recv();
    assert_eq!(ask["type"], "ask", "{ask}");
    // A newer build swaps the helper in at the same path.
    let next = exe.with_extension("next");
    std::fs::write(&next, "the new helper, longer").unwrap();
    std::fs::rename(&next, &exe).unwrap();
    // The next call is not this worker's: its connection closes unanswered, which the
    // bridge retries on the new worker with the same call_id.
    let (mut w2, mut r2) = agent(&h.socket());
    writeln!(
        w2,
        "{}",
        json!({"id": 2, "method": "tools/call", "name": "click", "session": "s2",
        "arguments": {"window_id": "1", "element_id": "e1"}, "call_id": "c2"})
    )
    .unwrap();
    let mut line = String::new();
    assert_eq!(r2.read_line(&mut line).unwrap(), 0, "answered by the old worker: {line}");
    // The call in flight is unaffected: it finishes on the old worker.
    h.send(json!({"type": "answer", "id": ask["id"], "answer": "allow_once"}));
    let done = recv(&mut r);
    assert_eq!(done["id"], 1);
    assert_eq!(done["result"]["is_error"], false, "{done}");
    // Then the worker says so and exits on its own, stdin still open.
    assert_eq!(h.recv(), json!({"type": "replaced"}));
    assert!(!h.socket().exists(), "the old worker stopped serving");
    assert_eq!(h.finish(), EXIT_OK);
    let _ = std::fs::remove_file(&exe);
}

fn call(w: &mut UnixStream, id: u64, name: &str, arguments: Value) {
    writeln!(
        w,
        "{}",
        json!({"id": id, "method": "tools/call", "name": name, "session": "s", "label": "Claude Code",
               "arguments": arguments, "call_id": format!("c{id}")})
    )
    .unwrap();
}

#[test]
fn an_agents_actions_reach_the_host_as_activity_and_its_turn_end_ends_it() {
    let mut h = Harness::start("act", fake, ASK_TIMEOUT);
    assert_eq!(h.configure(json!({"mode": "fullAccess"}))["type"], "ready");
    let (mut w, mut r) = agent(&h.socket());
    // A point click (after a screenshot) draws the cursor, so the turn end has one to hide; an
    // element click is an accessibility action and draws none.
    call(&mut w, 9, "screenshot", json!({"window_id": "1"}));
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    call(&mut w, 1, "click", json!({"window_id": "1", "x": 10, "y": 100, "observe": false}));
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    // A look may come first, before the call names its app: the line that names it.
    let line = loop {
        let line = h.recv_activity();
        if line["app"].is_object() {
            break line;
        }
    };
    assert_eq!(line["session"], "s", "{line}");
    assert_eq!(line["label"], "Claude Code");
    assert!(line["app"]["id"].as_str().is_some_and(|id| !id.is_empty()), "{line}");
    assert!(line["app"]["pid"].as_u64().is_some(), "{line}");
    assert!(line["at_ms"].as_i64().is_some());
    // The turn ends: the session's line says ended.
    writeln!(w, "{}", json!({"id": 2, "method": "session/idle", "session": "s"})).unwrap();
    let _ = recv(&mut r);
    loop {
        let line = h.recv_activity();
        if line["ended"] == true {
            assert_eq!(line["session"], "s");
            break;
        }
    }
    assert_eq!(h.finish(), EXIT_OK);
}

#[test]
fn show_window_raises_the_agents_last_window_and_show_cursor_needs_a_cursor() {
    let mut h = Harness::start("raise", fake, ASK_TIMEOUT);
    assert_eq!(h.configure(json!({"mode": "fullAccess"}))["type"], "ready");
    // No agent worked yet: nothing to raise, no cursor to show.
    h.send(json!({"type": "window/raise", "session": "s", "id": 1}));
    let answer = h.recv();
    assert_eq!((answer["type"].as_str(), answer["id"].as_u64()), (Some("session"), Some(1)));
    assert_eq!(answer["error"]["code"], "no_window", "{answer}");
    h.send(json!({"type": "cursor/spotlight", "session": "s", "id": 2}));
    assert_eq!(h.recv()["result"]["shown"], false);
    let (mut w, mut r) = agent(&h.socket());
    // A point click glides the cursor (an element click draws none): its point is Show Cursor's.
    call(&mut w, 3, "screenshot", json!({"window_id": "1"}));
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    call(&mut w, 6, "click", json!({"window_id": "1", "x": 10, "y": 100, "observe": false}));
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    h.send(json!({"type": "window/raise", "session": "s", "id": 4}));
    let answer = h.recv();
    assert_eq!(answer["result"]["raised"], true, "{answer}");
    assert_eq!(answer["result"]["window"], "1");
    assert!(answer["result"]["pid"].as_u64().is_some());
    h.send(json!({"type": "cursor/spotlight", "session": "s", "id": 5}));
    assert_eq!(h.recv()["result"]["shown"], true);
    assert_eq!(h.finish(), EXIT_OK);
}

#[test]
fn stop_and_resume_answer_when_asked_and_the_activity_says_stopped() {
    let mut h = Harness::start("stopact", fake, ASK_TIMEOUT);
    assert_eq!(h.configure(json!({"mode": "fullAccess"}))["type"], "ready");
    let (mut w, mut r) = agent(&h.socket());
    call(&mut w, 1, "click", json!({"window_id": "1", "element_id": "e1", "observe": false}));
    assert_eq!(recv(&mut r)["result"]["is_error"], false);
    assert!(h.recv_activity()["stopped"].is_null());
    h.send(json!({"type": "session", "action": "stop", "session": "s", "label": "Claude Code", "id": 7}));
    let answer = h.recv();
    assert_eq!(answer["id"], 7);
    assert_eq!(answer["result"], json!({"session": "s", "stopped": true, "changed": true}));
    // The stopped line was written before the answer.
    assert!(h.activity.iter().any(|l| l["stopped"] == true), "{:?}", h.activity);
    h.send(json!({"type": "session", "action": "resume", "session": "s", "id": 8}));
    assert_eq!(h.recv()["result"]["stopped"], false);
    h.send(json!({"type": "session", "action": "pause", "session": "s", "id": 9}));
    assert_eq!(h.recv()["error"]["code"], "bad_request");
    assert_eq!(h.finish(), EXIT_OK);
}
