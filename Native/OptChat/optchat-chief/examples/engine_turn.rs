//! One Chief turn through `EnginePort` against a running cmux engine: the
//! end-to-end check of the engine port (lane E). Not a test; run it by hand
//! where an engine runs:
//!
//! ```sh
//! CMUX_ENGINE_WS_URL=ws://127.0.0.1:3773 CMUX_ENGINE_TOKEN_FILE=/path/token \
//!   cargo run --example engine_turn -- --harness codex --cwd /tmp/chief-e2e "Say hello in five words."
//! ```
//!
//! It creates a session (an engine thread) the way the Chief's turn does:
//! a turn preset with a system prompt, env and `--setting-sources`, a
//! session env, a stop condition and a tag longer than the engine's old
//! 64-character cap. It prints the thread's `sessionOptions` as the engine
//! stored them, sends the prompt, waits for the turn's answer, folds the
//! session's events with `fold::TurnFold` and prints the entries, the reply
//! and the session summary. Exit 0 only when the turn ended without an
//! error, the fold produced a reply, the session's folder is set and the
//! engine kept the options.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::mpsc::channel;
use std::time::{Duration, Instant};

use optchat_chief::acpmux::{AgentPort, Preset, SessionSpec, TurnSignal, chief_tags};
use optchat_chief::engine_port::wire::{Connection, StreamItem};
use optchat_chief::engine_port::{EnginePort, Source};
use optchat_chief::fold::TurnFold;
use serde_json::{Value, json};

const PRESET: &str = "optchat-chief-e2e";

/// The first `sessionOptions` anywhere in `value`.
fn find_options(value: &Value) -> Option<Value> {
    match value {
        Value::Object(map) => map
            .get("sessionOptions")
            .cloned()
            .or_else(|| map.values().find_map(find_options)),
        Value::Array(items) => items.iter().find_map(find_options),
        _ => None,
    }
}

/// The first `key` anywhere in `value`.
fn find_key(value: &Value, key: &str) -> Option<Value> {
    match value {
        Value::Object(map) => map
            .get(key)
            .cloned()
            .or_else(|| map.values().find_map(|v| find_key(v, key))),
        Value::Array(items) => items.iter().find_map(|v| find_key(v, key)),
        _ => None,
    }
}

/// The thread's `sessionOptions` (with its `tags` added) from a fresh
/// `subscribeThread` snapshot.
fn stored_options(source: &Source, thread: &str) -> Option<Value> {
    let endpoint = source.read().ok()?;
    let (closed_tx, _closed_rx) = channel();
    let conn = Connection::open(&endpoint, closed_tx).ok()?;
    let (tx, rx) = channel();
    let id = conn
        .subscribe(
            "orchestration.subscribeThread",
            json!({"threadId": thread}),
            move |item| {
                if let StreamItem::Value(v) = item {
                    let _ = tx.send(v);
                }
            },
        )
        .ok()?;
    let found = rx
        .recv_timeout(Duration::from_secs(15))
        .ok()
        .and_then(|snapshot| {
            let mut options = find_options(&snapshot)?;
            options["tags"] = find_key(&snapshot, "tags").unwrap_or(Value::Null);
            Some(options)
        });
    conn.interrupt(&id);
    conn.close();
    found
}

fn main() {
    let mut args = std::env::args().skip(1);
    let (mut harness, mut cwd, mut model, mut prompt) = (
        "claude".to_owned(),
        "/tmp/chief-engine-e2e".to_owned(),
        None,
        None,
    );
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--harness" => harness = args.next().expect("--harness NAME"),
            "--cwd" => cwd = args.next().expect("--cwd DIR"),
            "--model" => model = args.next(),
            _ => prompt = Some(arg),
        }
    }
    let prompt = prompt.unwrap_or_else(|| "Reply with exactly: engine port ok".into());
    std::fs::create_dir_all(&cwd).expect("creating the cwd");
    let source = Source::from_env()
        .expect("no engine endpoint (CMUX_ENGINE_WS_URL + CMUX_ENGINE_TOKEN_FILE)");
    // A turn preset as host.rs builds one: system prompt, env (one name the
    // engine refuses, logged), isolation args.
    let preset = Preset {
        name: PRESET.into(),
        harness: harness.clone(),
        env: BTreeMap::from([
            ("OPTCHAT_E2E_PRESET".into(), "1".into()),
            ("CLAUDE_CODE_DISABLE_CLAUDE_MDS".into(), "1".into()),
            ("CODEX_HOME".into(), "/tmp/chief-e2e-codex".into()),
            // Refused by the engine: logged, never sent.
            ("SUBROUTER_SESSION_KEY".into(), "e2e".into()),
        ]),
        args: vec![
            "--setting-sources".into(),
            "project,local".into(),
            "--tools".into(),
            "Bash,Read".into(),
            "--disallowedTools".into(),
            "WebFetch,Bash(rm *)".into(),
            "--strict-mcp-config".into(),
        ],
        system_prompt: Some("You are the end-to-end Chief.".into()),
    };
    let port = EnginePort::with_presets(source.clone(), Some(preset), Vec::new());
    let (events_tx, events_rx) = channel();
    port.spawn_link(
        Arc::new(move |e| {
            let _ = events_tx.send(format!("{e:?}"));
        }),
        Arc::new(|line: &str| eprintln!("link: {line}")),
    );
    assert!(
        port.wait_connected(Duration::from_secs(20)),
        "the engine did not answer"
    );
    let catalog = port.harness_catalog().expect("harness catalog");
    eprintln!("catalog: {catalog}");
    let spec = SessionSpec {
        name: format!("chief-e2e-{}", std::process::id()),
        cwd: cwd.into(),
        harness,
        policy: "approve-all".into(),
        model,
        tags: {
            let mut tags = chief_tags("e2e", "turn");
            tags.insert("cmux.e2e.long".into(), "x".repeat(100));
            tags
        },
        env: BTreeMap::from([
            ("CMUX_WORKSPACE_ID".into(), "ws_e2e".into()),
            ("OPTCHAT_TURN_SEAL".into(), "seal".into()),
        ]),
        stop_condition: Some("The reply says engine port ok.".into()),
        ..SessionSpec::default()
    };
    let session = port.new_session(&spec).expect("new session");
    eprintln!("session {session}");
    let options = stored_options(&source, &session);
    println!("sessionOptions: {options:?}");
    let options_ok = options.as_ref().is_some_and(|o| {
        o["systemPrompt"]["mode"] == "replace"
            && o["settingSources"] == json!(["project", "local"])
            && o["stopCondition"] == "The reply says engine port ok."
            && o["tools"] == json!(["Bash", "Read"])
            && o["disallowedTools"] == json!(["WebFetch", "Bash(rm *)"])
            && [
                "CMUX_WORKSPACE_ID",
                "OPTCHAT_E2E_PRESET",
                "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
                "CODEX_HOME",
            ]
            .iter()
            .all(|k| {
                o["environmentKeys"]
                    .as_array()
                    .is_some_and(|a| a.contains(&json!(k)))
            })
            && !o.to_string().contains("SUBROUTER_SESSION_KEY")
            && !o.to_string().contains("ws_e2e")
            && o["tags"]
                .as_array()
                .is_some_and(|t| t.contains(&json!("cmux.chief=e2e")))
    });
    let (tx, rx) = channel();
    let started = Instant::now();
    port.start_prompt(
        &session,
        vec![json!({"type": "text", "text": prompt})],
        "e2e-1",
        tx,
    )
    .expect("start prompt");
    let mut signals = 0;
    let answer = loop {
        match rx.recv_timeout(Duration::from_secs(300)) {
            Ok(TurnSignal::Done(answer)) => break answer,
            Ok(TurnSignal::Lost) => panic!("the engine connection was lost during the turn"),
            Ok(_) => signals += 1,
            Err(_) => panic!("no answer in 300 s"),
        }
    };
    eprintln!(
        "answer after {:?} and {signals} signals: {answer:?}",
        started.elapsed()
    );
    let events = port.events(&session, 0).expect("events");
    let mut fold = TurnFold::new();
    for event in &events {
        eprintln!("event {} {} {}", event.seq, event.dir, event.kind);
        for entry in fold.apply(event) {
            println!("entry {:?}: {}", entry.kind, entry.text);
        }
    }
    while let Ok(e) = events_rx.try_recv() {
        eprintln!("agent event: {}", e.chars().take(200).collect::<String>());
    }
    let ended = fold.ended().cloned();
    let reply = fold.final_text();
    println!("ended: {ended:?}");
    println!("reply: {reply:?}");
    let summary = port.session(&session).ok().flatten();
    let cwd = summary.as_ref().map(|s| s.cwd.clone()).unwrap_or_default();
    let long_tag = summary
        .as_ref()
        .and_then(|s| s.tags.get("cmux.e2e.long"))
        .map_or(0, String::len);
    println!("session cwd: {cwd:?}, long tag value: {long_tag} chars");
    println!("options kept: {options_ok}");
    let _ = port.end_session(&session);
    let ok = answer.is_ok()
        && ended.is_some_and(|e| e.error.is_none())
        && reply.is_some()
        && !cwd.is_empty()
        && long_tag == 100
        && options_ok;
    std::process::exit(if ok { 0 } else { 1 });
}
