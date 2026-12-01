//! One Chief turn through `EnginePort` against a running cmux engine: the
//! end-to-end check of the engine port (lane E). Not a test; run it by hand
//! where an engine runs:
//!
//! ```sh
//! CMUX_ENGINE_WS_URL=ws://127.0.0.1:3773 CMUX_ENGINE_TOKEN_FILE=/path/token \
//!   cargo run --example engine_turn -- --harness codex --cwd /tmp/chief-e2e "Say hello in five words."
//! ```
//!
//! It creates a session (an engine thread) the way the Chief's turn does,
//! sends the prompt, waits for the turn's answer, folds the session's events
//! with `fold::TurnFold` and prints the entries and the reply. Exit 0 only
//! when the turn ended without an error and the fold produced a reply.

use std::sync::Arc;
use std::sync::mpsc::channel;
use std::time::{Duration, Instant};

use optchat_chief::acpmux::{AgentPort, SessionSpec, TurnSignal, chief_tags};
use optchat_chief::engine_port::{EnginePort, Source};
use optchat_chief::fold::TurnFold;
use serde_json::json;

fn main() {
    let mut args = std::env::args().skip(1);
    let (mut harness, mut cwd, mut model, mut prompt) =
        ("claude".to_owned(), "/tmp/chief-engine-e2e".to_owned(), None, None);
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
    let source = Source::from_env().expect("no engine endpoint (CMUX_ENGINE_WS_URL + CMUX_ENGINE_TOKEN_FILE)");
    let port = EnginePort::new(source);
    let (events_tx, events_rx) = channel();
    port.spawn_link(
        Arc::new(move |e| {
            let _ = events_tx.send(format!("{e:?}"));
        }),
        Arc::new(|line: &str| eprintln!("link: {line}")),
    );
    assert!(port.wait_connected(Duration::from_secs(20)), "the engine did not answer");
    let catalog = port.harness_catalog().expect("harness catalog");
    eprintln!("catalog: {catalog}");
    let spec = SessionSpec {
        name: format!("chief-e2e-{}", std::process::id()),
        cwd: cwd.into(),
        harness,
        policy: "approve-all".into(),
        model,
        tags: chief_tags("e2e", "turn"),
        ..SessionSpec::default()
    };
    let session = port.new_session(&spec).expect("new session");
    eprintln!("session {session}");
    let (tx, rx) = channel();
    let started = Instant::now();
    port.start_prompt(&session, vec![json!({"type": "text", "text": prompt})], "e2e-1", tx)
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
    eprintln!("answer after {:?} and {signals} signals: {answer:?}", started.elapsed());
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
    let _ = port.end_session(&session);
    let ok = answer.is_ok() && ended.is_some_and(|e| e.error.is_none()) && reply.is_some();
    std::process::exit(if ok { 0 } else { 1 });
}
