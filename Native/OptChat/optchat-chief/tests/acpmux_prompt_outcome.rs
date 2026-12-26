//! A Chief command can finish while the daemon is restarting. Ask for the
//! saved outcome using only its original identity, even after a second loss.

use crate::common;

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::sync::Arc;
use std::sync::mpsc::channel;

use optchat_chief::acpmux::{Acpmux, AgentEvent, AgentPort, TurnSignal};
use serde_json::{Value, json};

#[derive(Clone, Copy)]
enum Finish {
    Answer,
    Unknown,
    Interrupted,
    Stopped,
    Mismatched,
}

fn exercise(typed: bool, drops: usize, finish: Finish) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let (record, observed) = channel();
    std::thread::spawn(move || {
        let mut writes = 0;
        let mut reads = 0;
        for conn in listener.incoming().flatten() {
            let mut out = conn.try_clone().unwrap();
            for line in BufReader::new(conn).lines().map_while(Result::ok) {
                let req: Value = serde_json::from_str(&line).unwrap();
                let id = &req["id"];
                if id.is_null() {
                    continue;
                }
                let params = &req["params"];
                let result = match req["method"].as_str().unwrap() {
                    "_acpmux/watch" | "_acpmux/sessions" => json!({"sessions":[]}),
                    "session/prompt" => {
                        writes += 1;
                        assert_eq!(params["sessionId"], "main");
                        assert_eq!(params["_meta"]["acpmux"]["promptId"], "optchat:37");
                        if typed {
                            let error = json!({"code": -32000,"message":"upgrade","data":{"errorKind":"daemon.restarting"}});
                            let response = json!({"jsonrpc":"2.0", "id":id, "error":error});
                            writeln!(out, "{response}").unwrap();
                        }
                        break;
                    }
                    "_acpmux/wait" => {
                        assert_eq!(
                            params,
                            &json!({
                                "until":["promptOutcome"], "sessionId":"main","promptId":"optchat:37"
                            })
                        );
                        reads += 1;
                        if reads <= drops {
                            break;
                        }
                        record.send((writes, reads)).unwrap();
                        match finish {
                            Finish::Unknown => {
                                let error = json!({"code":-32602,"message":"no outcome","data":{"reason":"prompt_outcome_unknown"}});
                                let response = json!({"jsonrpc":"2.0","id":id,"error":error});
                                writeln!(out, "{response}").unwrap();
                                continue;
                            }
                            Finish::Interrupted => {
                                json!({"stopReason":null,"_meta":{"acpmux":{"status":"interrupted"}}})
                            }
                            Finish::Mismatched => {
                                json!({"stopReason":"end_turn","_meta":{"acpmux":{"promptId":"other"}}})
                            }
                            Finish::Stopped => json!({"stopReason":"cancelled"}),
                            Finish::Answer => {
                                json!({"stopReason":"end_turn","_meta":{"acpmux":{"promptId":"optchat:37"}}})
                            }
                        }
                    }
                    _ => json!({}),
                };
                let reply = json!({"jsonrpc":"2.0","id":id,"result":result});
                if writeln!(out, "{reply}").is_err() {
                    break;
                }
            }
        }
    });
    let port = Acpmux::new(socket, None, Vec::new());
    let (tx, events) = channel();
    port.spawn_link(
        Arc::new(move |e| {
            let _ = tx.send(e);
        }),
        Arc::new(|_| {}),
    );
    while !matches!(
        events.recv_timeout(common::WAIT).unwrap(),
        AgentEvent::Up(_)
    ) {}
    let (tx, rx) = channel();
    port.start_turn_prompt(
        "main",
        vec![json!({"type":"text","text":"open one workspace"})],
        "optchat:37",
        tx,
    )
    .unwrap();
    let mut caught_up = false;
    let mut handoffs = 0;
    let outcome = loop {
        match rx.recv_timeout(common::WAIT).unwrap() {
            TurnSignal::Handoff => handoffs += 1,
            TurnSignal::Noted => caught_up = true,
            TurnSignal::Done(result) => break result,
            TurnSignal::Lost => panic!("a lost reply would start a new turn for the same request"),
            _ => {}
        }
    };
    assert_eq!(observed.recv_timeout(common::WAIT).unwrap(), (1, drops + 1));
    assert_eq!(handoffs, drops + 1);
    assert!(
        caught_up,
        "read the intervening events even if no new ones arrive"
    );
    match finish {
        Finish::Answer => assert_eq!(outcome.unwrap()["stopReason"], "end_turn"),
        Finish::Stopped => assert_eq!(outcome.unwrap()["stopReason"], "cancelled"),
        Finish::Unknown | Finish::Mismatched | Finish::Interrupted => {
            assert!(outcome.unwrap_err().contains("confirm"));
        }
    }
}

#[test]
fn asks_only_for_the_original_outcome_after_a_restart_reply() {
    exercise(true, 0, Finish::Answer);
}

#[test]
fn a_second_disconnect_only_repeats_the_read() {
    exercise(false, 1, Finish::Answer);
}

#[test]
fn successive_short_lived_links_do_not_outwait_the_pending_prompt() {
    // A reconnect delay inherited across successes would reach 30 s
    // on the seventh link, past the receipt deadline. Still one write.
    exercise(false, 6, Finish::Answer);
}

#[test]
fn a_stop_during_the_handoff_stays_stopped() {
    exercise(false, 0, Finish::Stopped);
}

#[test]
fn no_receipt_is_not_a_refusal_or_a_success() {
    for finish in [Finish::Unknown, Finish::Interrupted, Finish::Mismatched] {
        exercise(false, 0, finish);
    }
}
