//! `cmux link agent preflight`: a Move to Cloud asks the machine whether it would take the chat
//! before anything moves (Leo, 2026-12-03: "it is taking 40+ seconds with nothing happening").
//! The two daemons are fakes that log every call: a refusal comes back with the machine's own
//! code and words, in well under a second, and neither side is asked to freeze, receive or
//! copy anything.
#![cfg(unix)]

use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

const SURFACE: u64 = 7;
const SESSION: &str = "acp_chat_1";
/// The refusal Leo's move got, from the machine's acpmux, at carry (cmux#73318).
const HARNESS_REFUSAL: &str = "acpmux refused the request: transfer.harness: this machine has no \
harness \"claude-internal router\"";

type Log = Arc<Mutex<Vec<String>>>;

fn serve(socket: &Path, side: &'static str, log: Log, handle: fn(&Value) -> Value) {
    let listener = UnixListener::bind(socket).unwrap();
    std::thread::spawn(move || {
        for connection in listener.incoming() {
            let Ok(connection) = connection else { return };
            let log = log.clone();
            std::thread::spawn(move || answer(connection, side, &log, handle));
        }
    });
}

fn answer(connection: UnixStream, side: &str, log: &Log, handle: fn(&Value) -> Value) {
    let mut writer = connection.try_clone().unwrap();
    for line in BufReader::new(connection).lines() {
        let Ok(line) = line else { return };
        let request: Value = serde_json::from_str(&line).unwrap();
        log.lock().unwrap().push(format!("{side}:{}", request["cmd"].as_str().unwrap_or("")));
        let mut reply = handle(&request);
        reply["id"] = request["id"].clone();
        if writeln!(writer, "{reply}").is_err() {
            return;
        }
    }
}

fn ok(data: Value) -> Value {
    json!({"ok": true, "data": data})
}

fn error(code: &str, message: &str) -> Value {
    json!({"ok": false, "error_code": code, "error": message})
}

/// The Mac's daemon: tab [`SURFACE`] holds chat [`SESSION`] on the router harness.
fn source(request: &Value) -> Value {
    match request["cmd"].as_str() {
        Some("agent-transfer-info") if request["surface"] == json!(SURFACE) => ok(json!({
            "session": SESSION, "tab": "tab_1",
            "info": {"harness": "claude-internal router", "family": "claude", "ownershipEpoch": 2}
        })),
        _ => error("agent_transfer.bad_request", "bad request"),
    }
}

fn identify(capabilities: &[&str]) -> Value {
    ok(json!({"capabilities": capabilities}))
}

/// A machine whose acpmux has no such harness: its preflight refuses as its receive would.
fn refusing_machine(request: &Value) -> Value {
    match request["cmd"].as_str() {
        Some("identify") => identify(&["agent-transfer-v1", "agent-transfer-preflight-v1"]),
        Some("agent-transfer-preflight") => {
            let manifest = &request["manifest"];
            assert_eq!(manifest["sessionId"], SESSION);
            assert_eq!(manifest["session"]["harness"], "claude-internal router");
            assert_eq!(manifest["harnessFamily"], "claude");
            assert_eq!(manifest["epoch"], 3, "one past the chat's own");
            assert_eq!(request["vm_kind"], "owner");
            error("agent_transfer.refused", HARNESS_REFUSAL)
        }
        _ => error("agent_transfer.bad_request", "bad request"),
    }
}

fn taking_machine(request: &Value) -> Value {
    match request["cmd"].as_str() {
        Some("identify") => identify(&["agent-transfer-v1", "agent-transfer-preflight-v1"]),
        Some("agent-transfer-preflight") => ok(json!({"takes": true, "env_lacking": ["API_KEY"]})),
        _ => error("agent_transfer.bad_request", "bad request"),
    }
}

/// A machine whose cmux-tui predates the question.
fn older_machine(request: &Value) -> Value {
    match request["cmd"].as_str() {
        Some("identify") => identify(&["agent-transfer-v1"]),
        _ => error("agent_transfer.bad_request", "bad request"),
    }
}

/// Runs the preflight against `machine`: its exit code, its one JSON line, its wall time and
/// every call either daemon took.
fn run(machine: fn(&Value) -> Value) -> (i32, Value, Duration, Vec<String>) {
    let dir = tempfile::Builder::new().prefix("cap").tempdir_in("/tmp").unwrap();
    let (from, to) = (dir.path().join("mac.sock"), dir.path().join("vm.sock"));
    let log: Log = Arc::default();
    serve(&from, "source", log.clone(), source);
    serve(&to, "target", log.clone(), machine);
    let start = Instant::now();
    let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .args(["link", "agent", "preflight", "--from-socket"])
        .arg(&from)
        .args(["--surface", &SURFACE.to_string(), "--to-socket"])
        .arg(&to)
        .args(["--vm-kind", "owner"])
        .output()
        .unwrap();
    let took = start.elapsed();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let lines: Vec<&str> = stdout.lines().collect();
    assert_eq!(
        lines.len(),
        1,
        "one JSON line: {stdout}{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let calls = log.lock().unwrap().clone();
    (output.status.code().unwrap(), serde_json::from_str(lines[0]).unwrap(), took, calls)
}

#[test]
fn a_refused_move_says_why_in_under_a_second_and_nothing_moves() {
    let (status, line, took, calls) = run(refusing_machine);
    assert_eq!(status, 1);
    assert_eq!(line["ok"], false);
    assert_eq!(line["error_code"], "agent_transfer.refused");
    assert_eq!(line["error"], HARNESS_REFUSAL, "the machine's own words");
    assert_eq!(line["side"], "target");
    // Three reads, and no begin (freeze), receive, write or finish on either side.
    assert_eq!(
        calls,
        ["target:identify", "source:agent-transfer-info", "target:agent-transfer-preflight"]
    );
    eprintln!(
        "time to refusal: {took:?} (process start to answer), the CLI's own total_ms {}",
        line["total_ms"]
    );
    assert!(took < Duration::from_secs(1), "refused in {took:?}");
}

#[test]
fn a_machine_that_takes_the_chat_says_so_with_what_it_lacks() {
    let (status, line, _, calls) = run(taking_machine);
    assert_eq!(status, 0);
    assert_eq!(line["takes"], true);
    assert_eq!(line["env_lacking"], json!(["API_KEY"]));
    assert!(!calls.iter().any(|call| call.ends_with("begin") || call.ends_with("receive")));
}

#[test]
fn an_older_machine_is_not_asked_and_the_move_goes_on() {
    let (status, line, _, calls) = run(older_machine);
    assert_eq!(status, 0);
    assert_eq!(line["unasked"], true);
    assert_eq!(calls, ["target:identify"]);
}

#[test]
fn usage() {
    let output = Command::new(env!("CARGO_BIN_EXE_cmux-tui"))
        .args(["link", "agent", "preflight", "--surface", "x"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(64));
}
