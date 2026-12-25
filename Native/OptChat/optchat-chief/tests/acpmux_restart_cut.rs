//! acpmux's stop answers a prompt still running as `daemon.restarting` (acpmux
//! `server/shutdown_drain.rs`, #50947): the turn is the session's, and the next daemon continues
//! it. On 2026-12-01 18:30 PT an acpmux restart answered three subagents' prompts so, and the
//! Chief host reported each as "(failed: acpmux is restarting; this request was cut before its
//! answer)" and marked it done, while acpmux went on running all three. Over the wire, that
//! answer is the link's end (`TurnSignal::Lost`), never the turn's answer.

use crate::common;

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};

use optchat_chief::acpmux::{Acpmux, AgentEvent, AgentPort, TurnSignal};
use serde_json::{Value, json};

/// A daemon that answers every prompt as its stop does, and an ordinary error for `"refuse"`.
fn serve(listener: UnixListener) {
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            std::thread::spawn(move || {
                let mut out = conn.try_clone().unwrap();
                for line in BufReader::new(conn).lines() {
                    let Ok(line) = line else { return };
                    let req: Value = serde_json::from_str(&line).unwrap();
                    let id = req["id"].clone();
                    let answer = match req["method"].as_str().unwrap_or_default() {
                        "session/prompt" if req["params"]["prompt"][0]["text"] == "delayed" => {
                            json!({"jsonrpc":"2.0","id":id,"result":{"stopReason":"steered"}})
                        }
                        "session/prompt" if req["params"]["prompt"][0]["text"] == "disconnect" => {
                            return;
                        }
                        "session/prompt" if req["params"]["prompt"][0]["text"] == "large" => {
                            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32603,"message":"agent answer was over the size limit"}})
                        }
                        "session/prompt" if req["params"]["prompt"][0]["text"] == "journal" => {
                            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32603,"message":"reply could not be logged","data":{"errorKind":"disk.full"}}})
                        }
                        "session/prompt" if req["params"]["prompt"][0]["text"] == "no-turn" => {
                            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"steer: no turn is running"}})
                        }
                        "session/prompt" if req["params"]["prompt"][0]["text"] == "refuse" => {
                            json!({
                                "jsonrpc": "2.0", "id": id,
                                "error": {"code": -32000, "message": "the harness refused the prompt"},
                            })
                        }
                        "session/prompt" => json!({
                            "jsonrpc": "2.0", "id": id,
                            "error": {
                                "code": -32000,
                                "message": "acpmux is restarting; this request was cut before its answer",
                                "data": {
                                    "reason": "daemon.restarting",
                                    "errorKind": "daemon.restarting",
                                    "retryable": true,
                                },
                            },
                        }),
                        "_acpmux/sessions" => {
                            json!({"jsonrpc": "2.0", "id": id, "result": {"sessions": []}})
                        }
                        _ => json!({"jsonrpc": "2.0", "id": id, "result": {}}),
                    };
                    if id.is_null() {
                        continue;
                    }
                    if writeln!(out, "{answer}").is_err() {
                        return;
                    }
                }
            });
        }
    });
}

fn linked() -> (tempfile::TempDir, Arc<Acpmux>) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    serve(UnixListener::bind(&socket).unwrap());
    let acpmux = Acpmux::new(socket, None, Vec::new());
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    acpmux.spawn_link(
        Arc::new(move |e| {
            let _ = tx.lock().unwrap().send(e);
        }),
        Arc::new(|_: &str| {}),
    );
    while !matches!(rx.recv_timeout(common::WAIT).unwrap(), AgentEvent::Up(_)) {}
    (dir, acpmux)
}

/// The prompt's end as the host's turn and subagent watchers see it.
fn end_of(acpmux: &Acpmux, text: &str) -> TurnSignal {
    let (tx, rx) = channel();
    acpmux
        .start_prompt(
            "s-1",
            vec![json!({"type": "text", "text": text})],
            "p-1",
            tx,
        )
        .unwrap();
    loop {
        if let end @ (TurnSignal::Done(_) | TurnSignal::Lost) =
            rx.recv_timeout(common::WAIT).unwrap()
        {
            return end;
        }
    }
}

#[test]
fn a_prompt_the_daemons_stop_cut_is_a_lost_link_not_a_failed_turn() {
    let (_dir, acpmux) = linked();
    let end = end_of(&acpmux, "Fix the crash.");
    assert!(
        matches!(end, TurnSignal::Lost),
        "the next daemon continues the turn: {end:?}"
    );
}

#[test]
fn any_other_error_still_ends_the_turn_as_failed() {
    let (_dir, acpmux) = linked();
    let end = end_of(&acpmux, "refuse");
    assert!(
        matches!(&end, TurnSignal::Done(Err(e)) if e == "the harness refused the prompt"),
        "{end:?}"
    );
}

#[test]
fn a_steer_lost_after_the_socket_write_is_not_proof_of_refusal() {
    for (text, unknown) in [
        ("disconnect", true),
        ("upgrade", true),
        ("large", true),
        ("journal", true),
        ("no-turn", false),
        ("refuse", true),
    ] {
        let (_dir, acpmux) = linked();
        let reason = acpmux
            .steer("s-1", vec![json!({"type":"text","text":text})], "p-1")
            .unwrap_err();
        assert_eq!(
            reason.contains("steer.receipt_unknown"),
            unknown,
            "{text}: {reason}"
        );
    }
}

#[test]
fn closing_a_turn_keeps_the_child_alive_until_receipt_collection() {
    let (_dir, acpmux) = linked();
    let wait = acpmux
        .start_steer("s-1", vec![json!({"type":"text","text":"delayed"})], "p-1")
        .unwrap();
    let (start, started) = channel();
    let (done, closed) = channel();
    let end = acpmux.clone();
    let worker = std::thread::spawn(move || {
        start.send(()).unwrap();
        done.send(end.end_session("s-1")).unwrap();
    });
    started.recv_timeout(common::WAIT).unwrap();
    acpmux.end_session("s-2").unwrap();
    assert!(
        closed
            .recv_timeout(std::time::Duration::from_millis(150))
            .is_err()
    );
    wait().unwrap();
    closed.recv_timeout(common::WAIT).unwrap().unwrap();
    worker.join().unwrap();
}
