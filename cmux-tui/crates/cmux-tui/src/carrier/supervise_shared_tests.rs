//! `carrier supervise --shared` with a shell stand-in for `carrier serve`:
//! each link's lines reach its own state machine, its answers come back
//! tagged, and links that never connect start no child.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::mpsc;

use super::super::supervise::{Config, Out};
use super::*;

const LINE_WAIT: Duration = Duration::from_secs(10);
const READY: &str =
    r#"printf '{"ok":true,"socket":"%s","route":"carrier"}\n' "$1" >&2; cat >/dev/null"#;

fn scratch(name: &str) -> PathBuf {
    let dir = PathBuf::from(format!("/tmp/cmux-sh-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn machine(n: usize) -> String {
    format!("vm_{n:020}")
}

/// A stand-in `carrier serve` for `socket`, that appends `machine` to `dir/launches` at each start.
fn stand_in(dir: &Path, machine: &str, socket: &str) -> Config {
    let launches = dir.join("launches").to_string_lossy().into_owned();
    let script = format!("echo {machine} >> \"$2\"\n{READY}");
    Config {
        program: PathBuf::from("/bin/sh"),
        args: vec!["-c".to_owned(), script, "sh".to_owned(), socket.to_owned(), launches],
        lease: PathBuf::from(format!("{socket}.supervise")),
        socket: socket.to_owned(),
        ready_deadline: Duration::from_secs(5),
        stop_grace: Duration::from_millis(300),
        kill_after: Duration::from_millis(300),
        lease_wait: Duration::from_secs(5),
        token_read_deadline: Duration::from_secs(30),
        refresh_delay: |_| Duration::from_secs(3600),
        check: |_| Ok(()),
    }
}

struct Harness {
    app: Option<mpsc::UnboundedSender<String>>,
    lines: mpsc::UnboundedReceiver<String>,
    done: tokio::task::JoinHandle<i32>,
    dir: PathBuf,
}

impl Harness {
    fn start(name: &str) -> Self {
        let dir = scratch(name);
        let (app, input) = mpsc::unbounded_channel();
        let (sink, lines) = mpsc::unbounded_channel();
        let out: Out = Arc::new(move |line| {
            let _ = sink.send(line);
        });
        let root = dir.clone();
        let done = tokio::spawn(shared(move |m: &str, s: &str| stand_in(&root, m, s), input, out));
        Self { app: Some(app), lines, done, dir }
    }

    fn socket(&self, n: usize) -> String {
        self.dir.join(format!("l{n}.sock")).to_string_lossy().into_owned()
    }

    fn send(&self, link: usize, line: Value) {
        let mut object = line.as_object().cloned().unwrap_or_default();
        object.insert("link".into(), json!(link));
        object.insert("machine".into(), json!(machine(link)));
        object.insert("socket".into(), json!(self.socket(link)));
        let _ = self.app.as_ref().expect("open").send(Value::Object(object).to_string());
    }

    /// The next line of `link` that has `key`, skipping others.
    async fn expect(&mut self, link: usize, key: &str) -> Value {
        loop {
            let line = tokio::time::timeout(LINE_WAIT, self.lines.recv())
                .await
                .unwrap_or_else(|_| panic!("no {key} line for link {link}"))
                .expect("the shared supervisor ended");
            let value: Value = serde_json::from_str(&line).expect("a JSON line");
            assert!(value.get("link").is_some(), "an untagged line: {line}");
            if value["link"] == json!(link) && value.get(key).is_some() {
                return value;
            }
        }
    }

    fn launches(&self) -> Vec<String> {
        std::fs::read_to_string(self.dir.join("launches"))
            .map(|text| text.lines().map(str::to_owned).collect())
            .unwrap_or_default()
    }

    async fn end(mut self) -> i32 {
        self.app = None;
        let code =
            tokio::time::timeout(LINE_WAIT, self.done).await.expect("exits").expect("joined");
        let _ = std::fs::remove_dir_all(&self.dir);
        code
    }
}

/// The ids of this process's children still running.
fn children() -> usize {
    let me = std::process::id().to_string();
    std::fs::read_dir("/proc")
        .map(|dir| {
            dir.filter_map(Result::ok)
                .filter_map(|entry| std::fs::read_to_string(entry.path().join("stat")).ok())
                .filter(|stat| {
                    stat.rsplit_once(") ")
                        .and_then(|(_, rest)| rest.split(' ').nth(1).map(|ppid| ppid == me))
                        .unwrap_or(false)
                })
                .count()
        })
        .unwrap_or(0)
}

#[tokio::test]
async fn each_links_lines_reach_its_own_machine_and_come_back_tagged() {
    let mut h = Harness::start("route");
    h.send(1, json!({"connect": 1, "keep_refusal": false}));
    h.send(2, json!({"connect": 1, "keep_refusal": false}));
    for link in [1, 2] {
        let read = h.expect(link, "read_token").await["read_token"].as_u64().expect("read id");
        h.send(link, json!({"token": read, "env": {"CMUX_CLOUD_ACCESS_TOKEN": "t"}}));
    }
    for link in [1, 2] {
        let resume = h.expect(link, "resume").await;
        assert_eq!(resume["socket"], json!(h.socket(link)), "{resume}");
        assert_eq!(resume["resume"], json!([1]));
    }
    let mut launched = h.launches();
    launched.sort();
    assert_eq!(launched, vec![machine(1), machine(2)]);
    // One link's stop leaves the other's serve running.
    h.send(1, json!({"stop": true}));
    h.expect(1, "exited").await;
    h.send(2, json!({"connect": 2, "keep_refusal": false}));
    assert_eq!(h.expect(2, "resume").await["socket"], json!(h.socket(2)));
    assert_eq!(h.launches().len(), 2, "link 2 kept its child");
    // A line for an exited link is skipped; the end of stdin ends the rest.
    h.send(1, json!({"connect": 3, "keep_refusal": false}));
    assert_eq!(h.end().await, 0);
}

#[tokio::test]
async fn many_links_that_never_connect_start_no_child() {
    let mut h = Harness::start("idle");
    for link in 0..120 {
        h.send(link, json!({"park": true}));
    }
    // Every link has its state machine: a dial ahead with no serve ready is answered.
    for link in 0..120 {
        h.send(link, json!({"ahead": link, "keep_ms": 10}));
    }
    for link in 0..120 {
        assert_eq!(h.expect(link, "ahead").await["held"], json!(false));
    }
    assert!(h.launches().is_empty());
    assert_eq!(children(), 0, "120 idle links run no process");
    assert_eq!(h.end().await, 0);
}

#[tokio::test]
async fn a_link_end_is_its_stop() {
    let mut h = Harness::start("end");
    h.send(7, json!({"connect": 1, "keep_refusal": false}));
    let read = h.expect(7, "read_token").await["read_token"].as_u64().expect("read id");
    h.send(7, json!({"token": read, "env": {"CMUX_CLOUD_ACCESS_TOKEN": "t"}}));
    h.expect(7, "resume").await;
    h.send(7, json!({"end": true}));
    assert_eq!(h.expect(7, "exited").await["exited"], json!(0));
    assert_eq!(h.end().await, 0);
}

#[test]
fn bad_lines_and_argv() {
    assert!(parse(&["supervise".into(), "--shared".into()]));
    assert!(!parse(&["supervise".into(), "--shared".into(), "x".into()]));
    assert!(!valid("vm_x", "/tmp/a.sock"));
    assert!(!valid(&machine(1), "relative.sock"));
    assert_eq!(tagged(3, r#"{"a":1}"#), r#"{"link":3,"a":1}"#);
    assert_eq!(tagged(3, "{}"), r#"{"link":3}"#);
}
