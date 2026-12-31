//! End-to-end tests for auto-enabled tail-first `historyLater` on `cmux link agent move`
//! (Wave 370A): small non-forked chats move whole; large (`>= 4 MiB`) and forked (`forkSeq > 0`)
//! chats automatically move tail-first (`keep_turns = 4`); `ACPMUX_MOVE_HISTORY_LATER` and
//! `--history-later` overrides win; and unsupported/failing targets fall back cleanly to full
//! transfer without error.
#![cfg(unix)]

use std::collections::HashMap;
use std::io::{BufRead as _, BufReader, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::process::Command;
use std::sync::{Arc, Mutex};

use base64::Engine as _;
use serde_json::{Value, json};
use tempfile::TempDir;

const SURFACE: u64 = 7;
const SESSION: &str = "acp_chat_auto_hl";
const FOUR_MIB: u64 = 4 * 1024 * 1024;

#[derive(Default)]
struct SourceState {
    history_bytes: u64,
    fork_seq: Option<u64>,
    later_cap: bool,
    preflight_cap: bool,
    later_ready: bool,
    history: Vec<u8>,
    tail: Vec<u8>,
    prepare_keep_turns: Vec<u64>,
    begin_prepares: Vec<Value>,
    began_staged: bool,
    lose_history_read: bool,
    calls: Vec<String>,
}

#[derive(Default)]
struct TargetState {
    later_cap: bool,
    later_ready: bool,
    reject_stage: bool,
    fail_stage_finish: bool,
    staged_bytes: HashMap<String, Vec<u8>>,
    received_bytes: HashMap<String, Vec<u8>>,
    log: Vec<u8>,
    history_installed: bool,
    lose_history_writes: usize,
    refuse_history_write: bool,
    lose_install_reply: bool,
    during_history: Option<Vec<u8>>,
    stage_count: usize,
    calls: Vec<String>,
}

fn manifest(id: &str, files: &[(&str, usize)], staged: bool) -> Value {
    let listed: Vec<Value> = files.iter().map(|(p, len)| json!({"path": p, "size": len})).collect();
    let mut out = json!({
        "schema": "acpmux.transfer.v1",
        "transferId": id,
        "prepareId": id,
        "sessionId": SESSION,
        "files": listed,
        "session": {"sessionId": SESSION, "harness": "claude"},
    });
    if staged {
        out["prefix"] = json!({"prepareId": "pre_1", "afterSeq": 7});
    }
    out
}

fn read_page(bytes: &[u8], offset: usize, limit: usize) -> Value {
    let start = offset.min(bytes.len());
    let end = start.saturating_add(limit).min(bytes.len());
    let data = base64::engine::general_purpose::STANDARD.encode(&bytes[start..end]);
    json!({"data": data, "next": end, "eof": end >= bytes.len()})
}

fn handle_source(state: &mut SourceState, req: &Value) -> Value {
    let cmd = req["cmd"].as_str().unwrap_or("");
    state.calls.push(format!("source:{cmd}"));
    match cmd {
        "identify" => {
            let mut caps = vec!["agent-transfer-v1"];
            if state.later_cap {
                caps.push("agent-transfer-history-later-v1");
            }
            if state.preflight_cap {
                caps.push("agent-transfer-preflight-v1");
            }
            json!({"ok": true, "data": {"capabilities": caps}})
        }
        "agent-transfer-info" => {
            let mut info = json!({
                "harness": "claude",
                "family": "claude",
                "ownershipEpoch": 1,
                "historyBytes": state.history_bytes,
            });
            if let Some(seq) = state.fork_seq {
                info["forkSeq"] = json!(seq);
            }
            json!({"ok": true, "data": {"session": SESSION, "tab": "tab_1", "info": info}})
        }
        "agent-transfer-history-ready" => {
            json!({"ok": true, "data": {"history_later": state.later_ready}})
        }
        "agent-transfer-prepare" => {
            if let Some(keep) = req["keep_turns"].as_u64() {
                state.prepare_keep_turns.push(keep);
            }
            json!({"ok": true, "data": {
                "prepare_id": "pre_1",
                "after_seq": 7,
                "history_later": true,
                "manifest": manifest("pre_1", &[("events/tail.ndjson", state.tail.len())], false),
            }})
        }
        "agent-transfer-begin" => {
            state.begin_prepares.push(req["prepare_id"].clone());
            state.began_staged = req["prepare_id"] == json!("pre_1");
            let mut data = json!({
                "transfer_id": "xfer_1",
                "source_session": SESSION,
                "tab": "tab_1",
                "manifest": if state.began_staged {
                    manifest("xfer_1", &[("events/delta.ndjson", 0)], true)
                } else {
                    manifest("xfer_1", &[("events/full.ndjson", state.history.len() + state.tail.len())], false)
                },
            });
            if state.began_staged {
                data["staged"] = json!(true);
                data["history_later"] = json!(true);
            }
            json!({"ok": true, "data": data})
        }
        "agent-transfer-read" => {
            let id = req["transfer_id"].as_str().unwrap_or("");
            let offset = req["offset"].as_u64().unwrap_or(0) as usize;
            let limit = req["limit"].as_u64().unwrap_or(1 << 20) as usize;
            if id == "pre_h" && offset > 0 && std::mem::take(&mut state.lose_history_read) {
                return Value::Null;
            }
            let bytes = match id {
                "pre_1" => state.tail.clone(),
                "pre_h" => state.history.clone(),
                "xfer_1" if state.began_staged => Vec::new(),
                _ => [state.history.as_slice(), state.tail.as_slice()].concat(),
            };
            json!({"ok": true, "data": read_page(&bytes, offset, limit)})
        }
        "agent-transfer-commit" => json!({"ok": true, "data": {"committed": true}}),
        "agent-transfer-history-export" => json!({"ok": true, "data": {
            "prepare_id": "pre_h",
            "through_seq": 7,
            "manifest": manifest("pre_h", &[("events/history.cspb", state.history.len())], false),
        }}),
        _ => json!({"ok": false, "error_code": "agent_transfer.bad_request", "error": cmd}),
    }
}

fn handle_target(state: &mut TargetState, req: &Value) -> Value {
    let cmd = req["cmd"].as_str().unwrap_or("");
    state.calls.push(format!("target:{cmd}"));
    match cmd {
        "identify" => {
            let mut caps = vec!["agent-transfer-v1"];
            if state.later_cap {
                caps.push("agent-transfer-history-later-v1");
            }
            json!({"ok": true, "data": {"capabilities": caps}})
        }
        "agent-transfer-history-ready" => {
            json!({"ok": true, "data": {"history_later": state.later_ready}})
        }
        "agent-transfer-stage" => {
            if state.reject_stage {
                return json!({
                    "ok": false,
                    "error_code": "agent_transfer.refused",
                    "error": "acpmux refused the request: transfer.stage: unsupported"
                });
            }
            state.stage_count += 1;
            let id = format!("stg_{}", state.stage_count);
            state.staged_bytes.insert(id.clone(), Vec::new());
            json!({"ok": true, "data": {"stage_id": id}})
        }
        "agent-transfer-write" => {
            let id = req["receive_id"].as_str().unwrap_or("").to_owned();
            let raw = base64::engine::general_purpose::STANDARD
                .decode(req["data"].as_str().unwrap_or(""))
                .unwrap_or_default();
            let history = req["path"] == "events/history.cspb";
            if history && state.refuse_history_write {
                // Even a refusal named like a local connection failure is a definitive answer.
                return json!({"ok": false, "error_code": "target_unreachable", "error": "refused"});
            }
            let next = if let Some(buf) = state.staged_bytes.get_mut(&id) {
                buf.extend_from_slice(&raw);
                buf.len()
            } else {
                let buf = state.received_bytes.entry(id).or_default();
                buf.extend_from_slice(&raw);
                buf.len()
            };
            if history && state.lose_history_writes > 0 {
                state.lose_history_writes -= 1;
                return Value::Null; // Staged the bytes, lost their acknowledgement.
            }
            json!({"ok": true, "data": {"next": next}})
        }
        "agent-transfer-stage-finish" => {
            if state.fail_stage_finish {
                let id = req["stage_id"].as_str().unwrap_or("");
                state.staged_bytes.remove(id);
                return json!({
                    "ok": false,
                    "error_code": "agent_transfer.refused",
                    "error": "acpmux refused the request: transfer.stage: corrupt"
                });
            }
            json!({"ok": true, "data": {"after_seq": 7, "records": 1}})
        }
        "agent-transfer-receive" => {
            if let Some(stage_id) = req["stage_id"].as_str()
                && let Some(staged) = state.staged_bytes.get(stage_id).cloned()
            {
                state.log = staged;
            }
            state.received_bytes.insert("rcv_1".into(), Vec::new());
            json!({"ok": true, "data": {"receive_id": "rcv_1", "session_id": SESSION}})
        }
        "agent-transfer-finish" => {
            if let Some(full) = state.received_bytes.get("rcv_1")
                && !full.is_empty()
            {
                state.log = full.clone();
            }
            json!({"ok": true, "data": {"session": {"sessionId": SESSION}}})
        }
        "agent-transfer-history-have" => {
            // The destination can take a new turn while it awaits the prefix.
            if let Some(turn) = state.during_history.take() {
                state.log.extend(turn);
            }
            json!({"ok": true, "data": {"have": []}})
        }
        "agent-transfer-history" => {
            let stage_id = req["stage_id"].as_str().unwrap_or("");
            if let Some(history) = state.staged_bytes.remove(stage_id) {
                let mut combined = history;
                combined.extend_from_slice(&state.log);
                state.log = combined;
            }
            state.history_installed = true;
            if state.lose_install_reply {
                return Value::Null;
            }
            json!({"ok": true, "data": {"through_seq": 7, "records": 5}})
        }
        _ => json!({"ok": false, "error_code": "agent_transfer.bad_request", "error": cmd}),
    }
}

fn spawn_daemon<S, F>(socket: &Path, state: Arc<Mutex<S>>, handler: F)
where
    S: Send + 'static,
    F: Fn(&mut S, &Value) -> Value + Send + Sync + 'static,
{
    let listener = UnixListener::bind(socket).expect("bind mock socket");
    let handler = Arc::new(handler);
    std::thread::spawn(move || {
        for conn in listener.incoming() {
            let Ok(stream) = conn else { return };
            let state = Arc::clone(&state);
            let handler = Arc::clone(&handler);
            std::thread::spawn(move || serve_conn(stream, &state, &*handler));
        }
    });
}

fn serve_conn<S>(
    stream: UnixStream,
    state: &Arc<Mutex<S>>,
    handler: &impl Fn(&mut S, &Value) -> Value,
) {
    let Ok(mut writer) = stream.try_clone() else { return };
    for line in BufReader::new(stream).lines() {
        let Ok(line) = line else { return };
        let Ok(req) = serde_json::from_str::<Value>(&line) else { return };
        let mut reply = {
            let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
            handler(&mut guard, &req)
        };
        if reply.is_null() {
            return; // Drop only this connection. Both peers keep their state.
        }
        reply["id"] = req["id"].clone();
        if writeln!(writer, "{reply}").is_err() {
            return;
        }
    }
}

struct World {
    dir: TempDir,
    source: Arc<Mutex<SourceState>>,
    target: Arc<Mutex<TargetState>>,
}

impl World {
    fn new(source_state: SourceState, target_state: TargetState) -> Self {
        let dir = TempDir::new().expect("tempdir");
        let source = Arc::new(Mutex::new(source_state));
        let target = Arc::new(Mutex::new(target_state));
        spawn_daemon(&dir.path().join("src.sock"), Arc::clone(&source), handle_source);
        spawn_daemon(&dir.path().join("dst.sock"), Arc::clone(&target), handle_target);
        Self { dir, source, target }
    }

    fn run_move(&self, extra_args: &[&str], env_val: Option<&str>) -> (i32, Value) {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_cmux-tui"));
        cmd.args([
            "link",
            "agent",
            "move",
            "--from-socket",
            self.dir.path().join("src.sock").to_str().expect("src utf8"),
            "--surface",
            &SURFACE.to_string(),
            "--to-socket",
            self.dir.path().join("dst.sock").to_str().expect("dst utf8"),
            "--cwd",
            "/tmp/project",
            "--state-dir",
            self.dir.path().join("state").to_str().expect("state utf8"),
        ])
        .args(extra_args)
        .env_remove("ACPMUX_MOVE_HISTORY_LATER");
        if let Some(val) = env_val {
            cmd.env("ACPMUX_MOVE_HISTORY_LATER", val);
        }
        let out = cmd.output().expect("run cmux link agent move");
        let code = out.status.code().unwrap_or(-1);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let parsed: Value = serde_json::from_str(stdout.trim()).unwrap_or_else(|e| {
            panic!(
                "invalid JSON stdout ({e}): {stdout:?}; stderr={}",
                String::from_utf8_lossy(&out.stderr)
            )
        });
        (code, parsed)
    }

    fn full_source_log(&self) -> Vec<u8> {
        let s = self.source.lock().unwrap_or_else(|e| e.into_inner());
        [s.history.as_slice(), s.tail.as_slice()].concat()
    }
}

fn base_source(history_bytes: u64, fork_seq: Option<u64>) -> SourceState {
    SourceState {
        history_bytes,
        fork_seq,
        later_cap: true,
        preflight_cap: true,
        later_ready: true,
        history: b"HIST-DATA-0123456789".to_vec(),
        tail: b"TAIL-DATA-ABCDEF".to_vec(),
        ..SourceState::default()
    }
}

fn base_target() -> TargetState {
    TargetState { later_cap: true, later_ready: true, ..TargetState::default() }
}

#[test]
fn small_non_forked_chat_does_not_auto_enable_history_later() {
    let world = World::new(base_source(4096, Some(0)), base_target());
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer.get("live_ms").is_none(), "small chat moves whole: {answer}");
    let src = world.source.lock().unwrap_or_else(|e| e.into_inner());
    assert!(src.prepare_keep_turns.is_empty());
    assert_eq!(src.begin_prepares, [Value::Null]);
    assert!(!src.calls.iter().any(|c| c == "source:agent-transfer-history-ready"));
    drop(src);
    assert_eq!(world.target.lock().unwrap_or_else(|e| e.into_inner()).log, world.full_source_log());
}

#[test]
fn large_chat_auto_enables_history_later_with_four_turns() {
    let world = World::new(base_source(FOUR_MIB, Some(0)), base_target());
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer["live_ms"].is_u64(), "expected tail-first live_ms: {answer}");
    assert_eq!(answer["history_records"], json!(5), "{answer}");
    let src = world.source.lock().unwrap_or_else(|e| e.into_inner());
    assert_eq!(src.prepare_keep_turns, [4]);
    assert_eq!(src.begin_prepares, [json!("pre_1")]);
    drop(src);
    let dst = world.target.lock().unwrap_or_else(|e| e.into_inner());
    assert!(dst.history_installed);
    assert_eq!(dst.log, world.full_source_log());
}

#[test]
fn forked_chat_auto_enables_history_later_even_when_local_events_small() {
    let world = World::new(base_source(1024, Some(42)), base_target());
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer["live_ms"].is_u64(), "expected tail-first live_ms for fork: {answer}");
    assert_eq!(world.source.lock().unwrap_or_else(|e| e.into_inner()).prepare_keep_turns, [4]);
    assert_eq!(world.target.lock().unwrap_or_else(|e| e.into_inner()).log, world.full_source_log());
}

#[test]
fn env_override_disables_or_sets_keep_turns_and_flag_still_works() {
    // Explicit 0 / false / off disables auto-enable even for a huge forked chat.
    for off in ["0", "false", "off"] {
        let world = World::new(base_source(FOUR_MIB * 10, Some(99)), base_target());
        let (code, answer) = world.run_move(&[], Some(off));
        assert_eq!(code, 0, "off={off}: {answer}");
        assert!(answer.get("live_ms").is_none(), "off={off} must disable auto historyLater");
        assert!(
            world.source.lock().unwrap_or_else(|e| e.into_inner()).prepare_keep_turns.is_empty()
        );
    }

    // Explicit ACPMUX_MOVE_HISTORY_LATER=8 sets keep_turns=8 even for a small chat.
    let world = World::new(base_source(512, Some(0)), base_target());
    let (code, answer) = world.run_move(&[], Some("8"));
    assert_eq!(code, 0, "{answer}");
    assert_eq!(world.source.lock().unwrap_or_else(|e| e.into_inner()).prepare_keep_turns, [8]);

    // Explicit --history-later 2 still works and overrides env.
    let world = World::new(base_source(512, Some(0)), base_target());
    let (code, answer) = world.run_move(&["--history-later", "2"], Some("0"));
    assert_eq!(code, 0, "{answer}");
    assert_eq!(world.source.lock().unwrap_or_else(|e| e.into_inner()).prepare_keep_turns, [2]);
}

#[test]
fn unsupported_or_rejecting_target_falls_back_cleanly_to_full_transfer() {
    // 1. Target lacks capability.
    let world = World::new(
        base_source(FOUR_MIB, Some(12)),
        TargetState { later_cap: false, later_ready: false, ..TargetState::default() },
    );
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer.get("live_ms").is_none(), "{answer}");
    assert!(world.source.lock().unwrap_or_else(|e| e.into_inner()).prepare_keep_turns.is_empty());
    assert_eq!(world.target.lock().unwrap_or_else(|e| e.into_inner()).log, world.full_source_log());

    // 2. Target advertises capability, but acpmux answers history_later: false.
    let world = World::new(
        base_source(FOUR_MIB, Some(12)),
        TargetState { later_cap: true, later_ready: false, ..TargetState::default() },
    );
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer.get("live_ms").is_none(), "{answer}");
    assert!(world.source.lock().unwrap_or_else(|e| e.into_inner()).prepare_keep_turns.is_empty());
    assert_eq!(world.target.lock().unwrap_or_else(|e| e.into_inner()).log, world.full_source_log());

    // 3. Target rejects agent-transfer-stage.
    let world = World::new(
        base_source(FOUR_MIB, Some(12)),
        TargetState {
            later_cap: true,
            later_ready: true,
            reject_stage: true,
            ..TargetState::default()
        },
    );
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer.get("live_ms").is_none(), "{answer}");
    assert_eq!(
        world.source.lock().unwrap_or_else(|e| e.into_inner()).begin_prepares,
        [Value::Null]
    );
    assert_eq!(world.target.lock().unwrap_or_else(|e| e.into_inner()).log, world.full_source_log());

    // 4. Target fails agent-transfer-stage-finish.
    let world = World::new(
        base_source(FOUR_MIB, Some(12)),
        TargetState {
            later_cap: true,
            later_ready: true,
            fail_stage_finish: true,
            ..TargetState::default()
        },
    );
    let (code, answer) = world.run_move(&[], None);
    assert_eq!(code, 0, "{answer}");
    assert!(answer.get("live_ms").is_none(), "{answer}");
    assert_eq!(
        world.source.lock().unwrap_or_else(|e| e.into_inner()).begin_prepares,
        [Value::Null]
    );
    assert!(world.target.lock().unwrap_or_else(|e| e.into_inner()).staged_bytes.is_empty());
    assert_eq!(world.target.lock().unwrap_or_else(|e| e.into_inner()).log, world.full_source_log());
}

fn assert_one_move(world: &World, attempts: usize) {
    let src = world.source.lock().unwrap_or_else(|e| e.into_inner());
    let dst = world.target.lock().unwrap_or_else(|e| e.into_inner());
    let count = |name: &str| src.calls.iter().chain(&dst.calls).filter(|c| *c == name).count();
    assert_eq!(count("source:agent-transfer-begin"), 1);
    assert_eq!(count("target:agent-transfer-receive"), 1);
    assert_eq!(count("target:agent-transfer-finish"), 1);
    assert_eq!(count("source:agent-transfer-commit"), 1);
    assert_eq!(count("source:agent-transfer-abort"), 0);
    assert_eq!(count("target:agent-transfer-receive-abort"), 0);
    assert_eq!(count("target:agent-transfer-history-have"), attempts);
    assert_eq!(count("source:agent-transfer-history-export"), attempts);
    let mut after = src.calls.iter().skip_while(|c| *c != "source:agent-transfer-commit").skip(1);
    assert!(after.all(|c| matches!(
        c.as_str(),
        "source:agent-transfer-history-export" | "source:agent-transfer-read"
    )));
}

#[test]
fn interrupted_history_recovers_without_another_move() {
    for lose_read in [true, false] {
        let mut source = base_source(FOUR_MIB, None);
        source.history = vec![b'x'; 1 << 20];
        source.history.extend_from_slice(b"first turn\nsecond turn\n");
        source.tail = b"last before move\n".to_vec();
        source.lose_history_read = lose_read;
        let turn = b"after move: prompt-971\nreply-971\n";
        let mut target = base_target();
        target.during_history = Some(turn.to_vec());
        target.lose_history_writes = usize::from(!lose_read);
        let world = World::new(source, target);
        let (code, answer) = world.run_move(&[], None);
        assert_eq!(code, 0, "{answer}");
        assert_eq!(answer["session_id"], SESSION);
        assert!(answer.get("history_error").is_none(), "{answer}");
        assert_one_move(&world, 2);
        assert_eq!(answer["history_through_seq"], 7);
        let mut expected = world.full_source_log();
        expected.extend_from_slice(turn);
        let dst = world.target.lock().unwrap_or_else(|e| e.into_inner());
        assert_eq!(dst.calls.iter().filter(|c| *c == "target:agent-transfer-history").count(), 1);
        assert!(dst.log == expected, "history, live tail and new turn must each appear once");
    }
}

#[test]
fn history_recovery_is_bounded_and_never_replays_install_or_refusal() {
    for (losses, refuse, installed, attempts) in
        [(2, false, false, 2), (0, true, false, 1), (0, false, true, 1)]
    {
        let mut target = base_target();
        target.lose_history_writes = losses;
        target.refuse_history_write = refuse;
        target.lose_install_reply = installed;
        let source = base_source(FOUR_MIB, None);
        let tail = source.tail.clone();
        let world = World::new(source, target);
        let (code, answer) = world.run_move(&[], None);
        assert_eq!(code, 0, "{answer}");
        assert!(answer["history_error"].is_string(), "{answer}");
        assert_one_move(&world, attempts);
        let expected = if installed { world.full_source_log() } else { tail };
        let dst = world.target.lock().unwrap_or_else(|e| e.into_inner());
        assert_eq!(dst.stage_count, 1 + attempts);
        assert_eq!(dst.history_installed, installed);
        assert_eq!(dst.log, expected);
    }
}
