//! Send now for a steer (Leo, 2026-10-20): Claude Code reads a steered line when its current step
//! ends; Send now stops that step so it reads the line at once. The stopped step's result ends
//! the prompt's turn, `cancelled`, and the steer runs as a turn of its own (`carry.rs`; Leo,
//! 2026-11-03: "idk why we're getting into these weird thinking states"). The lines are Claude Code's, in the order it wrote
//! them (cosmic-gray, 2026-10-20): the interrupted step's result comes before it reads the steer.
//! A steer comes sent now (`_meta.steerNow`, a queued prompt's Send now), or a waiting steer is
//! sent now later (`MUX_STEP_NOW`). Tests by steer-default (cmux/steer-now, ad34433a).

use super::*;

fn prompt(id: i64, text: &str, meta: Value) -> Message {
    Message::request(
        id,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}], "_meta": meta}),
    )
}

fn echo(line: &Value) -> Value {
    json!({"type": "user", "isReplay": true, "uuid": line["uuid"], "message": line["message"]})
}

fn is_interrupt(line: &Value) -> bool {
    line["type"] == "control_request" && line["request"]["subtype"] == "interrupt"
}

fn answer(msgs: &[Message], want: i64) -> Option<Value> {
    msgs.iter().find_map(|m| match m {
        Message::Response { id, result, .. } if *id == want => result.clone(),
        _ => None,
    })
}

const INTERRUPTED: &str = r#"{"type": "result", "subtype": "error_during_execution", "is_error": true, "result": null, "num_turns": 1}"#;
const DONE: &str = r#"{"type": "result", "subtype": "success", "is_error": false, "num_turns": 2, "result": "PINEAPPLE"}"#;

/// Runs a prompt that `stop` (a Stop) stops while steer 2 waits unread, then Claude Code's
/// lines to the turn's end; returns the turn prompt's answer.
async fn steered_turn(t: &Translator, stop: Message) -> (Vec<Value>, Value) {
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let steer_meta = json!({"steer": true});
    let Outbound::Lines(mut written) = t.outbound(&prompt(2, "reply PINEAPPLE", steer_meta)).await
    else {
        panic!()
    };
    let steer = written[0].clone();
    let Outbound::Lines(more) = t.outbound(&stop).await else { panic!("{stop:?}") };
    written.extend(more);
    let mut msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    assert!(answer(&msgs, 1).is_none(), "the stopped step ended the turn: {msgs:?}");
    msgs.extend(t.inbound(&echo(&steer)).await);
    assert_eq!(answer(&msgs, 2).unwrap()["stopReason"], "steered");
    written.extend(t.take_stdin_replies().await);
    msgs.extend(t.inbound(&serde_json::from_str(DONE).unwrap()).await);
    (written, answer(&msgs, 1).expect("the turn never ended"))
}

/// A steer without `steerNow` (Return, or `interrupt` for an agent that cannot steer) waits for
/// the step to end: it stops nothing.
#[tokio::test]
async fn a_steer_waits_for_the_step() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let meta = json!({"steer": true, "interrupt": true});
    let Outbound::Lines(written) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await else {
        panic!()
    };
    assert_eq!(written.len(), 1, "{written:?}");
}

#[tokio::test]
async fn send_now_with_no_steer_waiting_stops_nothing() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let now = Message::request(9, method::MUX_STEP_NOW, json!({"sessionId": "acp-1"}));
    let Outbound::Reply(reply) = t.outbound(&now).await else { panic!("it stopped the step") };
    assert_eq!(answer(&[reply], 9).unwrap()["interrupted"], false);
}

/// Stop stays a Stop: the steer it finds unread runs as one more turn, and that is stopped too.
#[tokio::test]
async fn stop_with_a_steer_waiting_still_ends_the_turn_stopped() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let stop = Message::notification(method::SESSION_CANCEL, json!({"sessionId": "acp-1"}));
    let (written, turn) = steered_turn(&t, stop).await;
    assert_eq!(written.iter().filter(|l| is_interrupt(l)).count(), 2, "{written:?}");
    assert_eq!(turn["stopReason"], "cancelled", "{turn}");
}

/// Claude Code's `interrupt` ends a foreground subagent with the step: while one runs, Send now
/// stops nothing and the steer is read at the next tool boundary. Background subagents and
/// background shells run on through it (`perTaskStopAffordance`, `stop_spares_background_tests.rs`),
/// so they no longer keep Send now from stopping the step (Leo, 2026-11-21: "They have tons of
/// helpers and they're not really responding to my messages").
async fn turn_with(t: &Translator, work: Value) {
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    t.inbound(&json!({"type": "assistant", "message": {"content": [work]}})).await;
}

fn agent(id: &str, background: bool) -> Value {
    json!({"type": "tool_use", "id": id, "name": "Agent", "input": {"description": "Review", "prompt": "review it", "run_in_background": background}})
}

fn shell(id: &str, background: bool) -> Value {
    json!({"type": "tool_use", "id": id, "name": "Bash", "input": {"command": "sleep 600", "run_in_background": background}})
}

#[tokio::test]
async fn a_steer_sent_now_never_stops_a_foreground_subagent() {
    for work in [agent("toolu_fg", false)] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        turn_with(&t, work.clone()).await;
        let meta = json!({"steer": true, "steerNow": true});
        let Outbound::Lines(written) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await else {
            panic!()
        };
        assert!(!written.iter().any(is_interrupt), "{work}: {written:?}");
        assert_eq!(written.len(), 1, "{work}: {written:?}");
    }
}

#[tokio::test]
async fn send_now_for_a_waiting_steer_never_stops_a_foreground_subagent() {
    for work in [agent("toolu_fg", false)] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        turn_with(&t, work.clone()).await;
        let steer = json!({"steer": true});
        let Outbound::Lines(_) = t.outbound(&prompt(2, "reply PINEAPPLE", steer)).await else {
            panic!()
        };
        let now = Message::request(9, method::MUX_STEP_NOW, json!({"sessionId": "acp-1"}));
        let Outbound::Reply(reply) = t.outbound(&now).await else {
            panic!("{work}: it stopped the step")
        };
        assert_eq!(answer(&[reply], 9).unwrap()["interrupted"], false, "{work}");
    }
}

/// A foreground shell alone is the step Send now stops: nothing else ends with it.
#[tokio::test]
async fn a_steer_sent_now_still_stops_a_foreground_shell() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    let meta = json!({"steer": true, "steerNow": true});
    let Outbound::Lines(written) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await else {
        panic!()
    };
    assert_eq!(written.iter().filter(|l| is_interrupt(l)).count(), 1, "{written:?}");
}

/// Send now ends the turn it stops (Leo, 2026-11-03: "idk why we're getting into these weird
/// thinking states"). The stopped step's result answers the prompt `cancelled`, carrying the
/// steer Claude Code has not read, and that steer runs as a turn of its own (`carry.rs`): it is
/// read into the carry and its `_meta.carried` prompt ends at that turn's result.
#[tokio::test]
async fn send_now_ends_the_stopped_turn_and_the_steer_runs_as_its_own() {
    let now = || Message::request(9, method::MUX_STEP_NOW, json!({"sessionId": "acp-1"}));
    let ways = [
        (json!({"steer": true, "steerNow": true, "promptId": "p-2"}), None),
        (json!({"steer": true, "promptId": "p-2"}), Some(now())),
    ];
    for (meta, stop) in ways {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
            panic!()
        };
        t.inbound(&echo(&first[0])).await;
        let Outbound::Lines(mut written) =
            t.outbound(&prompt(2, "reply PINEAPPLE", meta.clone())).await
        else {
            panic!()
        };
        let steer = written[0].clone();
        if let Some(stop) = &stop {
            let Outbound::Lines(more) = t.outbound(stop).await else { panic!("{stop:?}") };
            written.extend(more);
        }
        let stops: Vec<&Value> = written.iter().filter(|l| is_interrupt(l)).collect();
        assert_eq!(stops.len(), 1, "{meta}: only the step stops: {written:?}");
        if stop.is_some() {
            // Its ack answers the request.
            let ack = json!({"type": "control_response", "response": {"subtype": "success", "request_id": stops[0]["request_id"], "response": {}}});
            let answered = t.inbound(&ack).await;
            assert_eq!(answer(&answered, 9).unwrap()["interrupted"], true, "{answered:?}");
        }
        let msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
        let ended = answer(&msgs, 1).unwrap_or_else(|| panic!("{meta}: the turn stayed open"));
        assert_eq!(ended["stopReason"], "cancelled", "{meta}: {ended}");
        let carry = ended["_meta"]["claude"]["carried"].clone();
        assert_eq!(carry["promptIds"], json!(["p-2"]), "{meta}: {ended}");
        assert!(answer(&msgs, 2).is_none(), "{meta}: the steer is not read yet: {msgs:?}");
        // The steer's own turn: the hub's carried prompt writes nothing.
        let carried = Message::request(
            3,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [], "_meta": {"carried": true}}),
        );
        let Outbound::Lines(none) = t.outbound(&carried).await else {
            panic!("{meta}: the carried prompt was answered at once")
        };
        assert!(none.is_empty(), "{meta}: {none:?}");
        let msgs = t.inbound(&echo(&steer)).await;
        let read = answer(&msgs, 2).expect("the steer is answered at its echo");
        assert_eq!(read["stopReason"], "steered", "{meta}: {read}");
        assert_eq!(read["_meta"]["claude"]["carried"], carry["seq"], "{meta}: {read}");
        let msgs = t.inbound(&serde_json::from_str(DONE).unwrap()).await;
        let next = answer(&msgs, 3).expect("the steer's turn ends at its result");
        assert_eq!(next["stopReason"], "end_turn", "{meta}: {next}");
        assert!(answer(&msgs, 1).is_none(), "{meta}: {msgs:?}");
    }
}

/// Background helpers are no reason to leave the person's Send now unread: the step stops, once,
/// beside a background subagent, a background shell, or both, and nothing else is written.
#[tokio::test]
async fn send_now_stops_the_step_beside_background_subagents_and_shells() {
    let works = [
        vec![agent("toolu_bg", true)],
        vec![shell("toolu_sh", true)],
        vec![agent("toolu_bg", true), agent("toolu_bg2", true), shell("toolu_sh", true)],
    ];
    for work in works {
        for waiting in [false, true] {
            let t = Translator::new("acp-1".into(), "default", "haiku", "default");
            turn_with_all(&t, &work).await;
            let mut written = if waiting {
                let Outbound::Lines(lines) =
                    t.outbound(&prompt(2, "reply PINEAPPLE", json!({"steer": true}))).await
                else {
                    panic!()
                };
                // The person's Send now (the hub's `personSteerNow`): no note goes with it.
                let params =
                    json!({"sessionId": "acp-1", "_meta": {super::PERSON_STEER_NOW: true}});
                let now = Message::request(9, method::MUX_STEP_NOW, params);
                let Outbound::Lines(more) = t.outbound(&now).await else {
                    panic!("{work:?}: Send now stopped nothing")
                };
                [lines, more].concat()
            } else {
                let meta = json!({"steer": true, "steerNow": true});
                let Outbound::Lines(lines) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await
                else {
                    panic!()
                };
                lines
            };
            assert_eq!(
                written.iter().filter(|l| is_interrupt(l)).count(),
                1,
                "{work:?}: {written:?}"
            );
            written.retain(|l| !is_interrupt(l));
            assert_eq!(written.len(), 1, "only the steer's line: {work:?}: {written:?}");
        }
    }
}

async fn turn_with_all(t: &Translator, work: &[Value]) {
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    t.inbound(&json!({"type": "assistant", "message": {"content": work}})).await;
}

/// A steer that stops the step says so after its words: Claude Code answers the stopped step as
/// the user's rejection ("STOP what you are doing and wait for the user"), and lanes held on it
/// for hours as a person's stop (hold-no-lift, 2026-11-27). One that stops nothing says nothing.
#[tokio::test]
async fn a_steer_that_stops_the_step_says_no_one_stopped_you() {
    let text_of = |line: &Value| {
        line["message"]["content"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|b| b["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n")
    };
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    let meta = json!({"steer": true, "steerNow": true});
    let Outbound::Lines(written) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await else {
        panic!()
    };
    assert!(written.iter().any(is_interrupt), "{written:?}");
    let said = text_of(&written[0]);
    assert!(said.starts_with("reply PINEAPPLE"), "{said}");
    assert!(said.ends_with(super::steer_batch::STEP_STOPPED_NOTE), "{said}");

    for work in [agent("toolu_fg", false)] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        turn_with(&t, work).await;
        let meta = json!({"steer": true, "steerNow": true});
        let Outbound::Lines(written) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await else {
            panic!()
        };
        assert!(!text_of(&written[0]).contains("[acpmux]"), "{written:?}");
    }
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    let Outbound::Lines(written) =
        t.outbound(&prompt(2, "reply PINEAPPLE", json!({"steer": true}))).await
    else {
        panic!()
    };
    assert!(!text_of(&written[0]).contains("[acpmux]"), "{written:?}");

    // The person's own Send now asked for the stop: their words go alone, never followed by
    // "no one asked you to stop" (`PERSON_STEER_NOW`, set by the hub).
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    let meta = json!({"steer": true, "steerNow": true, super::PERSON_STEER_NOW: true});
    let Outbound::Lines(written) = t.outbound(&prompt(2, "Stop and answer me", meta)).await else {
        panic!()
    };
    assert!(written.iter().any(is_interrupt), "the person's Send now stops the step: {written:?}");
    assert_eq!(text_of(&written[0]), "Stop and answer me", "{written:?}");
}

/// A steer already written, stopped for later (`MUX_STEP_NOW`: a blocker's notice unread past
/// the urgent-steer watcher #75529 removed, or Send now on another session's message), gets the
/// same note as one sent now: Claude Code answers the stopped step "STOP ... wait for the user",
/// and a coordinator told Leo he had stopped it (Leo, 2026-12-01: "what stop? i never told you to
/// stop. wtf?", "this is false stop attribution"). The note goes in after the steer and before the
/// interrupt; the person's own steer (`PERSON_STEER_NOW`) goes without it.
#[tokio::test]
async fn a_waiting_steer_stopped_for_later_says_no_one_stopped_you() {
    for (params, noted) in [
        (json!({"sessionId": "acp-1"}), true),
        (json!({"sessionId": "acp-1", "_meta": {super::PERSON_STEER_NOW: true}}), false),
    ] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        turn_with(&t, shell("toolu_sh", false)).await;
        let Outbound::Lines(written) =
            t.outbound(&prompt(2, "[blocker] reply PINEAPPLE", json!({"steer": true}))).await
        else {
            panic!()
        };
        assert!(!written.iter().any(is_interrupt), "{written:?}");
        let now = Message::request(9, method::MUX_STEP_NOW, params.clone());
        let Outbound::Lines(stop) = t.outbound(&now).await else { panic!("{params}") };
        let at = stop.iter().position(is_interrupt).expect("the step stops");
        assert_eq!(at, stop.len() - 1, "{params}: the interrupt goes last: {stop:?}");
        let notes: Vec<&Value> = stop
            .iter()
            .filter(|l| {
                l["type"] == "user"
                    && l["message"]["content"][0]["text"] == super::steer_batch::STEP_STOPPED_NOTE
            })
            .collect();
        assert_eq!(notes.len(), usize::from(noted), "{params}: {stop:?}");
        // The note's echo answers nothing and changes nothing.
        if let Some(note) = notes.first() {
            let msgs = t.inbound(&echo(note)).await;
            assert!(msgs.is_empty(), "{params}: {msgs:?}");
        }
    }
}

/// acpmux's watchdog for an unread blocker (the urgent-steer watcher, removed by #75529) asks with
/// `by: STEP_BY_WATCHDOG`. Leo, 2026-12-01, on "You stopped after 4m 39s" over a turn this stop
/// ended: "what stop? i never told you to stop. wtf?", "this is false stop attribution".
fn watchdog(id: i64) -> Message {
    Message::request(
        id,
        method::MUX_STEP_NOW,
        json!({"sessionId": "acp-1", "by": STEP_BY_WATCHDOG}),
    )
}

/// While a tool call runs (any tool, foreground), the watchdog stops nothing: Claude Code would
/// tell the agent "The user doesn't want to proceed with this tool use ... STOP". The steer waits
/// for the call's result. A person's Send now still stops the same step.
#[tokio::test]
async fn the_watchdog_never_stops_a_running_tool_call() {
    let read = json!({"type": "tool_use", "id": "toolu_rd", "name": "Read", "input": {"file_path": "/tmp/x"}});
    for work in [shell("toolu_sh", false), read] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        turn_with(&t, work.clone()).await;
        let Outbound::Lines(_) =
            t.outbound(&prompt(2, "reply PINEAPPLE", json!({"steer": true}))).await
        else {
            panic!()
        };
        let Outbound::Reply(reply) = t.outbound(&watchdog(9)).await else {
            panic!("{work}: the watchdog stopped a running tool call")
        };
        let got = answer(&[reply], 9).unwrap();
        assert_eq!(got["interrupted"], false, "{work}: {got}");
        assert_eq!(got["held"], "tool_running", "{work}: {got}");
        let now = Message::request(10, method::MUX_STEP_NOW, json!({"sessionId": "acp-1"}));
        let Outbound::Lines(lines) = t.outbound(&now).await else {
            panic!("{work}: the person's Send now stopped nothing")
        };
        assert_eq!(lines.iter().filter(|l| is_interrupt(l)).count(), 1, "{work}: {lines:?}");
    }
}

/// Once the call's result came, the step waits on the model again (a request stuck on 429s, as
/// at 05:36Z that day): the watchdog stops it, and the turn it ends is `end_turn` with
/// `_meta.acpmux.stoppedBy` naming acpmux, never `cancelled` (every client's "You stopped").
/// The steer still runs as its own turn.
#[tokio::test]
async fn the_watchdogs_stop_ends_the_turn_as_acpmuxs_not_the_persons() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    t.inbound(&json!({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_sh", "content": "ok"}]}})).await;
    let meta = json!({"steer": true, "promptId": "p-2"});
    let Outbound::Lines(_) = t.outbound(&prompt(2, "reply PINEAPPLE", meta)).await else {
        panic!()
    };
    let Outbound::Lines(lines) = t.outbound(&watchdog(9)).await else {
        panic!("the watchdog stopped nothing on a step waiting on the model")
    };
    assert_eq!(lines.iter().filter(|l| is_interrupt(l)).count(), 1, "{lines:?}");
    let msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    let ended = answer(&msgs, 1).expect("the stopped step ended the turn");
    assert_eq!(ended["stopReason"], "end_turn", "{ended}");
    assert_eq!(ended["_meta"]["acpmux"]["stoppedBy"]["origin"], STEP_BY_WATCHDOG, "{ended}");
    assert_eq!(ended["_meta"]["claude"]["carried"]["promptIds"], json!(["p-2"]), "{ended}");
}

/// A person's Send now is the person's: its turn still ends `cancelled`, with no `stoppedBy`,
/// also right after a watchdog ask that held off.
#[tokio::test]
async fn a_persons_send_now_stays_the_persons() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    let Outbound::Lines(_) =
        t.outbound(&prompt(2, "reply PINEAPPLE", json!({"steer": true}))).await
    else {
        panic!()
    };
    let Outbound::Reply(_) = t.outbound(&watchdog(8)).await else { panic!() };
    let now = Message::request(9, method::MUX_STEP_NOW, json!({"sessionId": "acp-1"}));
    let Outbound::Lines(_) = t.outbound(&now).await else { panic!() };
    let msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    let ended = answer(&msgs, 1).expect("the stopped step ended the turn");
    assert_eq!(ended["stopReason"], "cancelled", "{ended}");
    assert!(ended["_meta"].get("acpmux").is_none(), "{ended}");
}

/// A person's Stop after the watchdog's stop wins: the turn ends `cancelled`, theirs.
#[tokio::test]
async fn a_persons_stop_after_the_watchdogs_is_the_persons() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let stop = Message::notification(method::SESSION_CANCEL, json!({"sessionId": "acp-1"}));
    let Outbound::Lines(first) = t.outbound(&prompt(1, "run sleep 25", json!({}))).await else {
        panic!()
    };
    t.inbound(&echo(&first[0])).await;
    let Outbound::Lines(written) =
        t.outbound(&prompt(2, "reply PINEAPPLE", json!({"steer": true}))).await
    else {
        panic!()
    };
    let Outbound::Lines(_) = t.outbound(&watchdog(9)).await else { panic!() };
    let Outbound::Lines(_) = t.outbound(&stop).await else { panic!() };
    let mut msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
    msgs.extend(t.inbound(&echo(&written[0])).await);
    msgs.extend(t.inbound(&serde_json::from_str(DONE).unwrap()).await);
    let ended = answer(&msgs, 1).expect("the turn ended");
    assert_eq!(ended["stopReason"], "cancelled", "{ended}");
    assert!(ended["_meta"].get("acpmux").is_none(), "{ended}");
}

#[tokio::test]
async fn yielding_a_text_step_preserves_unread_steers_in_both_orders() {
    for early in [true, false] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        assert!(t.yield_text_step(|_| true).await.is_none());
        let Outbound::Lines(first) = t.outbound(&prompt(1, "name a fruit", json!({}))).await else {
            panic!()
        };
        assert!(t.yield_text_step(|_| true).await.is_none(), "unread prompt");
        t.inbound(&echo(&first[0])).await;
        let correction = prompt(2, "reply PINEAPPLE", json!({"steer":true,"promptId":"p-2"}));
        let mut sent = None;
        if early {
            let Outbound::Lines(lines) = t.outbound(&correction).await else { panic!() };
            sent = Some(lines);
        }
        assert!(t.yield_text_step(|_| false).await.is_none(), "no sticky stop on a full pipe");
        let line = t.yield_text_step(|_| true).await.expect("a running text step");
        assert!(is_interrupt(&line));
        assert!(t.yield_text_step(|_| true).await.is_none(), "one interrupt per step");
        if !early {
            let Outbound::Lines(lines) = t.outbound(&correction).await else { panic!() };
            sent = Some(lines);
        }
        let msgs = t.inbound(&serde_json::from_str(INTERRUPTED).unwrap()).await;
        let ended = answer(&msgs, 1).expect("step ended");
        assert_eq!(
            ended["_meta"]["claude"]["carried"]["promptIds"],
            json!(["p-2"]),
            "{early}: {ended}"
        );
        assert!(t.yield_text_step(|_| true).await.is_none(), "held steer");
        let adopt = prompt(3, "", json!({"carried":true}));
        assert!(matches!(t.outbound(&adopt).await, Outbound::Lines(_)));
        assert!(t.yield_text_step(|_| true).await.is_none(), "adoption is not a replay echo");
        t.inbound(&echo(&sent.unwrap()[0])).await;
        assert!(t.yield_text_step(|_| true).await.is_some(), "carried correction is now running");
    }
}

#[tokio::test]
async fn a_claude_tool_in_flight_blocks_yield_even_before_the_hub_sees_it() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    turn_with(&t, shell("toolu_sh", false)).await;
    assert!(t.yield_text_step(|_| true).await.is_none());
}
