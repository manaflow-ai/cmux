//! The real acpmux port against a fake acpmux daemon on a Unix socket: the
//! link connects, routes notifications, and one turn runs over the wire.

mod common;

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use optchat_chief::acpmux::{Acpmux, AgentEvent, AgentPort, Preset, SessionSpec};
use optchat_chief::prompt::turn_blocks;
use optchat_chief::turn::{self, Interrupt, TurnStart};
use serde_json::{Value, json};

const WEEKLY: &str = "API Error: You've hit your weekly limit · resets Oct 30, 9am";

fn exit_failure(prompt: &str) -> Option<&'static str> {
    match prompt {
        "exit-quota" | "exit-quota-gap" | "exit-direct-limit" => Some(WEEKLY),
        "exit-error" => Some("connection error"),
        "exit-provider" => Some("API Error: 503"),
        _ => None,
    }
}

/// The events one prompt records, in the shapes acpmux stores them.
fn turn_events(prompt_id: &str) -> Vec<Value> {
    let update = |kind: &str, mut u: Value| {
        u["sessionUpdate"] = json!(kind);
        (
            kind.to_owned(),
            "in",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "agent-1", "update": u}}),
        )
    };
    let raw = vec![
        (
            "user_message".to_owned(),
            "mux",
            json!({"promptId": prompt_id, "text": "..."}),
        ),
        (
            "turn_started".to_owned(),
            "mux",
            json!({"promptId": prompt_id}),
        ),
        update(
            "agent_message_chunk",
            json!({"content": {"type": "text", "text": "Reading."}}),
        ),
        update(
            "agent_thought_chunk",
            json!({"content": {"type": "text", "text": "hmm"}}),
        ),
        update(
            "tool_call",
            json!({"toolCallId": "tc1", "title": "Read x", "status": "in_progress", "rawInput": {"path": "x"}, "_meta": {"claude": {"tool": "Read"}}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId": "tc1", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "x holds 1"}}]}),
        ),
        update(
            "agent_message_chunk",
            json!({"content": {"type": "text", "text": "x is 1."}}),
        ),
        (
            "turn_end".to_owned(),
            "mux",
            json!({"stopReason": "end_turn"}),
        ),
    ];
    raw.into_iter()
        .enumerate()
        .map(|(i, (kind, dir, msg))| json!({"seq": i + 1, "at": 1, "dir": dir, "kind": kind, "msg": msg}))
        .collect()
}

// A page ends after the first tool finishes or after it asks permission.
// Its successor includes the work that is already happening unseen.
fn add_gap_events(events: &mut Vec<Value>, prompt: &str) {
    if prompt.ends_with("permission-gap") {
        let permission =
            |kind: &str, msg: Value| json!({"seq":0, "at":1, "dir":"mux", "kind":kind, "msg":msg});
        let request = permission(
            "permission_request",
            json!({"permissionId":"p", "request":{"toolCall":{"toolCallId":"tc1"}}}),
        );
        let approved = permission(
            "permission_decision",
            json!({"permissionId":"p","outcome":{"outcome":"selected","optionId":"yes"}}),
        );
        events.splice(5..5, [request, approved]);
    } else {
        let mut next = events[4..6].to_vec();
        for e in &mut next {
            e["msg"]["params"]["update"]["toolCallId"] = json!("tc2");
        }
        events.splice(6..6, next);
    }
    if matches!(prompt, "progress-gap" | "silent-gap") {
        events[2]["kind"] = json!("agent_thought_chunk");
    }
    for (i, e) in events.iter_mut().enumerate() {
        e["seq"] = json!(i + 1);
    }
}

fn interrupted_reply_events(prompt: &str) -> Vec<Value> {
    let mut events = turn_events(prompt);
    events.truncate(2);
    let chunk = |seq: u64, id: &str, text: &str| {
        json!({"seq":seq,"at":1,"dir":"in","kind":"agent_message_chunk",
        "msg":{"method":"session/update","params":{"sessionId":"agent-1","update":{
            "sessionUpdate":"agent_message_chunk","messageId":id,
            "_meta":{"codex":{"phase":"final_answer"}},
            "content":{"type":"text","text":text}
        }}}})
    };
    events.extend([
        chunk(3, "old", ""),
        chunk(4, "old", "draft"),
        json!({"seq":5,"at":1,"dir":"mux","kind":"steer_read",
            "msg":{"promptId":"optchat-steer:turn:paged:5"}}),
        chunk(6, "old", " old"),
        chunk(7, "old", " tail"),
        chunk(8, "new", ""),
        chunk(9, "new", "ans"),
        chunk(10, "new", "wer"),
        json!({"seq":11,"at":1,"dir":"mux","kind":"turn_end","msg":{"stopReason":"end_turn"}}),
    ]);
    events
}

fn streamed_exit(events: &mut Vec<Value>) {
    let mut chunk = events[5].clone();
    chunk["msg"]["params"]["update"] = json!({
        "sessionUpdate":"tool_call_update","toolCallId":"tc1","status":"in_progress",
        "_meta":{"terminal_output":{"terminal_id":"tc1","data":"receipt QZ-318"}}
    });
    events[5]["msg"]["params"]["update"] = json!({
        "sessionUpdate":"tool_call_update","toolCallId":"tc1","status":"completed",
        "rawOutput":{"exit_code":0}
    });
    events.insert(5, chunk);
    for (i, e) in events.iter_mut().enumerate() {
        e["seq"] = json!(i + 1);
    }
}

fn serve(listener: UnixListener, requests: Arc<Mutex<Vec<Value>>>, fail_presets: bool) {
    serve_with(listener, requests, fail_presets, &[]);
}

/// The first of `set`'s keys (in acpmux's order: sorted) that a daemon
/// knowing none of `unknown` refuses.
fn refused_key(set: &Value, unknown: &[&str]) -> Option<String> {
    let mut keys: Vec<&String> = set.as_object()?.keys().collect();
    keys.sort();
    keys.into_iter()
        .find(|k| unknown.contains(&k.as_str()))
        .cloned()
}

/// `unknown`: preset keys this acpmux does not know (`args` before #17283,
/// `systemPrompt` before the preset system prompt), refused as its
/// `_acpmux/presets` handler does ("unknown preset key").
fn serve_with(
    listener: UnixListener,
    requests: Arc<Mutex<Vec<Value>>>,
    fail_presets: bool,
    unknown: &'static [&'static str],
) {
    serve_with_history(listener, requests, fail_presets, unknown, Vec::new());
}

fn serve_with_history(
    listener: UnixListener,
    requests: Arc<Mutex<Vec<Value>>>,
    fail_presets: bool,
    unknown: &'static [&'static str],
    history: Vec<Value>,
) {
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let mut events = history.clone();
            let requests = requests.clone();
            std::thread::spawn(move || {
                let mut out = conn.try_clone().unwrap();
                let mut deferred_answer = None;
                let mut hidden_tool = 0;
                let mut final_failures = 0;
                let mut first_failures = 0;
                let mut delayed_snapshot = false;
                let mut refused_cancel = false;
                let mut resumed = false;
                let mut page_ready_at = None;
                let mut carried_page_lost = false;
                let mut refused_catalog = false;
                let mut send = |v: Value| writeln!(out, "{v}").unwrap();
                for line in BufReader::new(&conn).lines() {
                    let Ok(line) = line else { return };
                    let req: Value = serde_json::from_str(&line).unwrap();
                    requests.lock().unwrap().push(req.clone());
                    let id = req["id"].clone();
                    let reply =
                        |result: Value| json!({"jsonrpc": "2.0", "id": id, "result": result});
                    match req["method"].as_str().unwrap() {
                        "initialize" if unknown.contains(&"resume-only") => {
                            send(reply(
                                json!({"_meta":{"acpmux":{"features":["sessionResume"]}}}),
                            ));
                        }
                        "session/resume" if unknown.contains(&"resume-only") => {
                            assert_eq!(req["params"]["sessionId"], "saved");
                            resumed = true;
                            send(reply(json!({})));
                        }
                        "_acpmux/events" if unknown.contains(&"broken-journal") => {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"journal failed"}}),
                            );
                        }
                        "_acpmux/info" | "_acpmux/events"
                            if unknown.contains(&"empty-replacement") =>
                        {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"no session matches s-1"}}),
                            );
                        }
                        method
                            if refused_catalog
                                && (method == "_acpmux/info"
                                    || (method == "_acpmux/events"
                                        && unknown.contains(&"lost-history"))) =>
                        {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"no session matches s-1"}}),
                            );
                        }
                        "_acpmux/info" if unknown.contains(&"changed-during-lookup") => {
                            send(reply(
                                json!({"sessionId":"s-1","name":"old","harness":"claude","status":"idle","stateSeq":1}),
                            ));
                        }
                        "_acpmux/info" if unknown.contains(&"changed-before-missing") => {
                            send(
                                json!({"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{
                                    "sessionId":"s-1","session":{"sessionId":"s-1","name":"old","harness":"unknown-harness",
                                    "status":"idle","stateSeq":2}
                                }}),
                            );
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32002,"message":"no session matches s-1"}}),
                            );
                        }
                        "_acpmux/harnesses"
                            if unknown.contains(&"changed-during-lookup") && !refused_catalog =>
                        {
                            refused_catalog = true;
                            send(
                                json!({"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{
                                    "sessionId":"s-1","session":{"sessionId":"s-1","name":"old","harness":"unknown-harness",
                                    "status":"idle","stateSeq":3}
                                }}),
                            );
                            send(reply(common::catalog()));
                        }
                        "_acpmux/info" if unknown.contains(&"slow-catalog") => {
                            send(reply(
                                json!({"sessionId":"s-1","name":"x","harness":"pi","status":"idle"}),
                            ));
                        }
                        "_acpmux/harnesses" if unknown.contains(&"late-refusal") => {
                            refused_catalog = true;
                            std::thread::sleep(Duration::from_millis(850));
                            send(reply(
                                json!({"harnesses":{"pi":{"argv":["claude"],"family":"claude","kind":"acp"}}}),
                            ));
                        }
                        "_acpmux/harnesses" if unknown.contains(&"slow-catalog") => {
                            std::thread::sleep(Duration::from_secs(4));
                            send(reply(
                                json!({"harnesses":{"pi":{"argv":["/usr/bin/pi"],"family":"pi","kind":"acp"}}}),
                            ));
                        }
                        "_acpmux/info" if unknown.contains(&"broken-journal") => {
                            let status = if unknown.contains(&"waiting") {
                                "waiting"
                            } else {
                                "running"
                            };
                            send(reply(json!({"sessionId":"s-1","name":"x","status":status})));
                        }
                        "_acpmux/events" if unknown.contains(&"resume-only") => {
                            send(reply(json!({"events":[]})));
                            if resumed {
                                send(
                                    json!({"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"saved","seq":12,"dir":"mux","kind":"background_turn","msg":{"state":"ended","id":"next"}}}),
                                );
                            }
                        }
                        "initialize" if unknown.contains(&"prompt-steer") => {
                            send(reply(
                                json!({"_meta":{"acpmux":{"features":["steerRunningPrompt"]}}}),
                            ));
                        }
                        "initialize" if unknown.contains(&"prompt-stop") => {
                            send(reply(
                                json!({"_meta":{"acpmux":{"features":["cancelRunningPrompt"]}}}),
                            ));
                        }
                        "session/cancel" if unknown.contains(&"prompt-stop") => {
                            send(reply(json!({"accepted":true})));
                        }
                        "initialize" if unknown.contains(&"text-only") => {
                            send(reply(
                                json!({"_meta":{"acpmux":{"features":["stopIfIdle","cancelTextAtRevision"]}}}),
                            ));
                        }
                        "session/cancel"
                            if unknown.contains(&"text-only") && deferred_answer.is_some() =>
                        {
                            // The snapshot from the last history read is
                            // already obsolete when this reaches the daemon.
                            if events.len() == 4 {
                                events = turn_events("interrupt-text");
                                send(
                                    json!({"jsonrpc":"2.0","id":id,"error":{"code":-32030,"message":"tool started"}}),
                                );
                            } else {
                                send(reply(json!({"accepted":true})));
                            }
                            send(deferred_answer.take().unwrap());
                        }
                        "session/cancel" if unknown.contains(&"closed-stop") => {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"session has no live agent"}}),
                            );
                        }
                        "_acpmux/kill" if unknown.contains(&"early-stop") && !refused_cancel => {
                            refused_cancel = true;
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32030,"message":"unadopted host"}}),
                            );
                        }
                        "_acpmux/info" if unknown.contains(&"legacy-stop") => {
                            let status = if unknown.contains(&"closed-stop") {
                                "closed"
                            } else {
                                "idle"
                            };
                            send(reply(json!({"sessionId":"s-1","name":"x","status":status})));
                        }
                        "session/cancel" if unknown.contains(&"text-only") => {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32030,"message":"revision moved"}}),
                            );
                        }
                        "session/cancel"
                            if unknown.contains(&"cancel-outage") && !refused_cancel =>
                        {
                            refused_cancel = true;
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"host moving"}}),
                            );
                        }
                        "_acpmux/kill"
                            if unknown.contains(&"stale-drain")
                                && req["params"]["ifIdle"] == true
                                && req["params"]["expectRevision"]
                                    != events.last().unwrap()["seq"] =>
                        {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32030,"message":"revision moved"}}),
                            );
                        }
                        "_acpmux/info"
                            if unknown.contains(&"changed-at-kill")
                                || unknown.contains(&"changed-at-purge") =>
                        {
                            send(reply(
                                json!({"sessionId":"s-1","name":"old","harness":"claude","status":"idle","stateSeq":1}),
                            ));
                        }
                        "_acpmux/kill"
                            if unknown.contains(&"changed-at-kill")
                                || unknown.contains(&"changed-at-purge") =>
                        {
                            refused_catalog = true;
                            send(
                                json!({"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{
                                    "sessionId":"s-1","session":{"sessionId":"s-1","name":"old","harness":"unknown-harness",
                                    "status":"idle","stateSeq":6}
                                }}),
                            );
                            if unknown.contains(&"drop-purge-reply") {
                                return;
                            }
                            if unknown.contains(&"changed-at-kill") {
                                send(
                                    json!({"jsonrpc":"2.0","id":id,"error":{"code":-32002,"message":"no session matches s-1"}}),
                                );
                            } else {
                                send(reply(json!({})));
                                if unknown.contains(&"drop-after-ack") {
                                    return;
                                }
                            }
                        }
                        "initialize" if unknown.contains(&"guarded-close") => {
                            send(reply(
                                json!({"_meta":{"acpmux":{"features":["stopIfIdle"]}}}),
                            ));
                        }
                        "_acpmux/kill"
                            if req["params"]["sessionId"]
                                .as_str()
                                .is_some_and(|s| s.starts_with("work-")) =>
                        {
                            let session = req["params"]["sessionId"].as_str().unwrap();
                            let what = session.trim_start_matches("work-");
                            let actual = if what == "other" {
                                "work-other-id"
                            } else {
                                session
                            };
                            let why = if what == "stale" { "revision" } else { "busy" };
                            let busy = if matches!(what, "stale" | "other") {
                                "process"
                            } else {
                                what
                            };
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32030,"message":"busy","data":{"sessionId":actual, "revision":55,"reason":why,"busyWith":busy}}}),
                            );
                        }
                        "_acpmux/kill" if req["params"]["sessionId"] == "busy-shell" => {
                            send(
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32030,"message":"revision moved"}}),
                            );
                        }
                        "_acpmux/watch" => {
                            send(reply(json!({})));
                            send(
                                json!({"jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": {"sessionId": "c9", "session": {"sessionId": "c9", "name": "kid", "status": "running", "tags": {"mux.parent": "optchat-chief"}}}}),
                            );
                            // A turn Claude Code ran on its own in a session no
                            // turn of this host runs (acpmux SessionEvent shape).
                            send(
                                json!({"jsonrpc": "2.0", "method": "_acpmux/event", "params": {"sessionId": "kept-1", "seq": 9, "dir": "mux", "kind": "background_turn", "msg": {"state": "ended", "id": "b1", "cause":{"origin":"original-bash"}, "trigger": "task_notification", "reason": "result"}}}),
                            );
                        }
                        "_acpmux/sessions" => send(reply(
                            json!({"sessions": [{"sessionId": "old", "name": "x", "status": "idle"}]}),
                        )),
                        "session/new" => {
                            let mut answer = json!({"sessionId": "s-1"});
                            let harness = &req["params"]["_meta"]["acpmux"]["harness"];
                            let speed = match harness.as_str() {
                                Some("codex-app-server") => "priority",
                                Some("codex-acp") => "fast",
                                Some("codex-old") => "on",
                                _ => "",
                            };
                            if !speed.is_empty() {
                                answer["configOptions"] = json!([{"id":"fast-mode","options":[
                                    {"value":"off"}, {"value":speed}, {"value":"ultrafast"}
                                ]}]);
                            }
                            send(reply(answer));
                        }
                        // A selected peer's response names its provenance; old
                        // daemons answered with the local catalog and no marker.
                        method @ ("_acpmux/harnesses" | "_acpmux/harness/health") => {
                            let mut result = if method == "_acpmux/harnesses" {
                                common::catalog()
                            } else {
                                json!({"harnesses": []})
                            };
                            match req["params"]["_meta"]["acpmux"]["peer"].as_str() {
                                Some("mini") => result["peer"] = json!("mini"),
                                Some("wrong-marker") => result["peer"] = json!("elsewhere"),
                                _ => {}
                            }
                            send(reply(result));
                        }
                        "_acpmux/presets"
                            if refused_key(&req["params"]["set"], unknown).is_some() =>
                        {
                            let key = refused_key(&req["params"]["set"], unknown).unwrap();
                            send(
                                json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": format!("unknown preset key {key:?}; use harness, model, effort, policy, env, args, description")}}),
                            )
                        }
                        "_acpmux/presets" if fail_presets => send(
                            json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": "Method not found: _acpmux/presets"}}),
                        ),
                        // A steer: acpmux answers once the harness read it, or
                        // refuses when the session cannot steer now.
                        "session/prompt"
                            if req["params"]["_meta"]["acpmux"]["steer"] == json!(true) =>
                        {
                            if req["params"]["prompt"][0]["text"] == "refuse" {
                                send(
                                    json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": "steer.unavailable: the session has no running turn that its agent can steer"}}),
                                );
                            } else {
                                send(reply(
                                    json!({"stopReason": "steered", "_meta": {"acpmux": {"steer": true}}}),
                                ));
                            }
                        }
                        "session/prompt" => {
                            let prompt_id = req["params"]["_meta"]["acpmux"]["promptId"]
                                .as_str()
                                .unwrap()
                                .to_owned();
                            events = turn_events(&prompt_id);
                            if prompt_id == "interrupt-text" {
                                events.truncate(4);
                                deferred_answer = Some(reply(json!({"stopReason":"end_turn"})));
                                send(
                                    json!({"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s-1","seq":4,"dir":"in","kind":"agent_thought_chunk"}}),
                                );
                                continue;
                            }
                            // One notification wakes the reader. No further
                            // signal can rescue a missed interrupt retry.
                            let notify = if prompt_id.starts_with("exit-draft-gap-") {
                                events = interrupted_reply_events(&prompt_id);
                                final_failures = usize::MAX;
                                &events[..0]
                            } else if prompt_id.starts_with("exit-") {
                                streamed_exit(&mut events);
                                let failure = exit_failure(&prompt_id);
                                if prompt_id == "exit-reset" || failure.is_some() {
                                    // A command returned a receipt before the model failed.
                                    events[2]["kind"] = json!("agent_thought_chunk");
                                    events.truncate(7);
                                    if let Some(error) = failure
                                        && prompt_id != "exit-direct-limit"
                                    {
                                        events.push(json!({"seq":8,"at":1,"dir":"mux","kind":"turn_error","msg":{"error":error}}));
                                    }
                                }
                                first_failures = match prompt_id.as_str() {
                                    "exit-first" | "exit-stalled" | "exit-reset" => 1,
                                    "exit-unknown" => usize::MAX,
                                    "exit-after-adoption" => 4,
                                    _ => usize::from(failure.is_some()),
                                };
                                final_failures = match prompt_id.as_str() {
                                    "exit-first"
                                    | "exit-stalled"
                                    | "exit-unknown"
                                    | "exit-after-adoption"
                                    | "exit-reset"
                                    | "exit-busy"
                                    | "exit-edge"
                                    | "exit-deadline" => 0,
                                    "exit-twice" => 2,
                                    "exit-never" | "exit-pending" | "exit-cancelled"
                                    | "exit-quota-gap" => usize::MAX,
                                    _ => usize::from(failure.is_none()),
                                };
                                if matches!(
                                    prompt_id.as_str(),
                                    "exit-twice" | "exit-busy" | "exit-edge"
                                ) {
                                    &events[4..5]
                                } else {
                                    &events[..0]
                                }
                            } else if matches!(
                                prompt_id.as_str(),
                                "carry-last"
                                    | "carry-error"
                                    | "carry-gapped"
                                    | "carry-final-gap"
                                    | "carry-late-final-gap"
                                    | "carry-report-final-gap"
                            ) {
                                if prompt_id == "carry-gapped" {
                                    first_failures = 7;
                                }
                                let mux = |kind: &str, msg: Value| json!({"at":1, "dir":"mux", "kind":kind, "msg":msg});
                                let mut tool = events[4..6].to_vec();
                                for event in &mut tool {
                                    event["msg"]["params"]["update"]["toolCallId"] =
                                        json!("carried-read");
                                }
                                events.push(mux(
                                    "turn_result",
                                    json!({"status":"completed","carriedTo":{"turnId":"t2"}}),
                                ));
                                events.push(mux(
                                    "turn_started",
                                    json!({"carried":["optchat-steer:x:1"]}),
                                ));
                                events.extend(tool);
                                if matches!(
                                    prompt_id.as_str(),
                                    "carry-final-gap"
                                        | "carry-late-final-gap"
                                        | "carry-report-final-gap"
                                ) {
                                    let mut answer = events[6].clone();
                                    answer["msg"]["params"]["update"]["content"]["text"] =
                                        json!("Complete in T2.");
                                    events.push(answer);
                                }
                                if prompt_id == "carry-error" {
                                    for e in &mut events {
                                        if e["kind"] == "agent_message_chunk" {
                                            e["kind"] = json!("agent_thought_chunk");
                                        }
                                    }
                                    events.push(mux(
                                        "turn_error",
                                        json!({"error":"connection error"}),
                                    ));
                                    events.push(mux(
                                        "turn_result",
                                        json!({"status":"failed","error":"connection error"}),
                                    ));
                                } else {
                                    events.push(mux("turn_end", json!({})));
                                    events.push(mux("turn_result", json!({"status":"completed"})));
                                }
                                if prompt_id == "carry-report-final-gap" {
                                    events.push(mux("background_turn",json!({"id":"ordinary","state":"started","trigger":"scheduled"})));
                                    events.push(mux(
                                        "permission_request",
                                        json!({"permissionId":"outside","request":{"options":[]}}),
                                    ));
                                }
                                for (i, e) in events.iter_mut().enumerate() {
                                    e["seq"] = json!(i + 1);
                                }
                                &events[..0]
                            } else if matches!(prompt_id.as_str(), "live-slow" | "live-outage") {
                                events.truncate(4);
                                &events[3..4]
                            } else if prompt_id.ends_with("-gap") {
                                add_gap_events(&mut events, &prompt_id);
                                hidden_tool = 5;
                                &events[4..5]
                            } else {
                                &events[..]
                            };
                            for e in notify {
                                if e["dir"] == "in" {
                                    let mut params = e["msg"]["params"].clone();
                                    params["sessionId"] = json!("s-1");
                                    params["_meta"] =
                                        json!({"acpmux": {"seq": e["seq"], "kind": e["kind"]}});
                                    send(
                                        json!({"jsonrpc": "2.0", "method": "session/update", "params": params}),
                                    );
                                } else {
                                    let mut ev = e.clone();
                                    ev["sessionId"] = json!("s-1");
                                    send(
                                        json!({"jsonrpc": "2.0", "method": "_acpmux/event", "params": ev}),
                                    );
                                }
                            }
                            let answer = if let Some(error) = exit_failure(&prompt_id) {
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":error}})
                            } else if matches!(
                                prompt_id.as_str(),
                                "exit-unknown" | "exit-reset" | "exit-after-adoption"
                            ) {
                                json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"API Error: 503"}})
                            } else {
                                let stop =
                                    if matches!(prompt_id.as_str(), "exit-cancelled" | "live-slow")
                                    {
                                        "cancelled"
                                    } else {
                                        "end_turn"
                                    };
                                reply(json!({"stopReason":stop}))
                            };
                            if prompt_id == "exit-deadline" {
                                events.truncate(7);
                                continue;
                            }
                            if matches!(
                                prompt_id.as_str(),
                                "paged-live"
                                    | "exit-twice"
                                    | "exit-busy"
                                    | "exit-edge"
                                    | "live-slow"
                                    | "live-outage"
                            ) || hidden_tool > 0
                            {
                                deferred_answer = Some(answer);
                            } else {
                                send(answer);
                            }
                        }
                        "session/cancel"
                            if hidden_tool > 0
                                || (deferred_answer.is_some()
                                    && events[0]["msg"]["promptId"] == "live-slow") =>
                        {
                            hidden_tool = 0;
                            send(reply(json!({})));
                            send(deferred_answer.take().unwrap());
                        }
                        "_acpmux/info"
                            if events.first().is_some_and(|e| {
                                e["msg"]["promptId"]
                                    .as_str()
                                    .is_some_and(|id| id.ends_with("final-gap"))
                            }) =>
                        {
                            send(reply(
                                json!({"sessionId":"s-1","name":"x","status":"waiting"}),
                            ));
                        }
                        "_acpmux/events" => {
                            let after = req["params"]["afterSeq"].as_u64().unwrap();
                            let prompt = events.first().map(|e| &e["msg"]["promptId"]);
                            if prompt.is_some_and(|p| p == "interrupt-text") {
                                let page: Vec<_> = events
                                    .iter()
                                    .filter(|e| e["seq"].as_u64().unwrap() > after)
                                    .collect();
                                send(reply(json!({"events":page})));
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "exit-hard") {
                                if after == 0 {
                                    send(reply(json!({"events": &events[..6], "hasMore":true})));
                                } else {
                                    send(reply(json!({"events":&events[after as usize..]})));
                                }
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "stop-page") {
                                if after < 7 {
                                    send(reply(
                                        json!({"events": &events[after as usize..7],"hasMore":true}),
                                    ));
                                } else {
                                    send(
                                        json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"last page unavailable"}}),
                                    );
                                }
                                continue;
                            }
                            if prompt.is_some_and(|p| {
                                p == "carry-final-gap"
                                    || p == "carry-late-final-gap"
                                    || p == "carry-report-final-gap"
                            }) {
                                if after == 0 && prompt.is_some_and(|p| p == "carry-late-final-gap")
                                {
                                    send(reply(json!({"events": &events[..11]})));
                                    let mut params = events[11]["msg"]["params"].clone();
                                    params["sessionId"] = json!("s-1");
                                    send(
                                        json!({"jsonrpc":"2.0","method":"session/update","params":params}),
                                    );
                                } else if (after as usize) < events.len() {
                                    send(reply(
                                        json!({"events":&events[after as usize..],"hasMore":true}),
                                    ));
                                } else {
                                    send(
                                        json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"unrelated tail unavailable"}}),
                                    );
                                }
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "live-outage") {
                                send(
                                    json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"history unavailable"}}),
                                );
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "legacy-stop" || p == "early-stop") {
                                let result = reply(
                                    json!({"events":&events[after as usize..],"hasMore":false}),
                                );
                                if after == 0
                                    && unknown.contains(&"legacy-stop")
                                    && !unknown.contains(&"closed-stop")
                                {
                                    let mut late = conn.try_clone().unwrap();
                                    std::thread::spawn(move || {
                                        std::thread::sleep(Duration::from_millis(725));
                                        let _ = writeln!(late, "{result}");
                                    });
                                } else {
                                    send(result);
                                }
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "stale-drain") {
                                if !delayed_snapshot {
                                    delayed_snapshot = true;
                                    let mut late = conn.try_clone().unwrap();
                                    let snapshot =
                                        reply(json!({"events":&events[..6],"hasMore":false}));
                                    std::thread::spawn(move || {
                                        std::thread::sleep(Duration::from_millis(725));
                                        let _ = writeln!(late, "{snapshot}");
                                    });
                                } else {
                                    send(reply(
                                        json!({"events":&events[after as usize..],"hasMore":false}),
                                    ));
                                }
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "orphan-slow") {
                                let mut late = conn.try_clone().unwrap();
                                let end = if after == 0 { 6 } else { events.len() };
                                let result = reply(
                                    json!({"events":&events[after as usize..end],"hasMore":end<events.len()}),
                                );
                                std::thread::spawn(move || {
                                    std::thread::sleep(Duration::from_millis(3200));
                                    let _ = writeln!(late, "{result}");
                                });
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "live-slow") {
                                let mut late = conn.try_clone().unwrap();
                                let page = &events[after as usize..];
                                let result = reply(json!({"events": page}));
                                std::thread::spawn(move || {
                                    std::thread::sleep(Duration::from_millis(3200));
                                    let _ = writeln!(late, "{result}");
                                });
                                continue;
                            }
                            if prompt.is_some_and(|p| {
                                p == "carry-last" || p == "carry-error" || p == "carry-gapped"
                            }) {
                                match after {
                                    0 if prompt.is_some_and(|p| p == "carry-gapped") => {
                                        send(reply(json!({"events":&events[..11],"hasMore":true})));
                                    }
                                    11 if first_failures > 0 => {
                                        first_failures -= 1;
                                        send(
                                            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"carried command in progress"}}),
                                        );
                                    }
                                    11 if prompt.is_some_and(|p| p == "carry-gapped") => {
                                        send(reply(json!({"events":&events[11..]})));
                                    }
                                    0 if prompt.is_some_and(|p| p == "carry-error") => {
                                        send(reply(json!({"events":&events[..10]})));
                                        let mut params = events[10]["msg"]["params"].clone();
                                        params["sessionId"] = json!("s-1");
                                        send(
                                            json!({"jsonrpc":"2.0","method":"session/update","params":params}),
                                        );
                                    }
                                    10 if prompt.is_some_and(|p| p == "carry-error") => {
                                        send(reply(
                                            json!({"events":&events[10..12],"hasMore":true}),
                                        ));
                                    }
                                    0 => send(reply(json!({"events":&events[..10]}))),
                                    10 => send(reply(json!({"events":&events[10..11]}))),
                                    11 => send(reply(
                                        json!({"events":&events[11..12],"hasMore":true}),
                                    )),
                                    12 if !carried_page_lost => {
                                        carried_page_lost = true;
                                        send(
                                            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"missing carry end"}}),
                                        );
                                    }
                                    _ => send(reply(json!({"events":&events[after as usize..]}))),
                                }
                                continue;
                            }
                            if prompt.is_some_and(|p| p == "exit-busy" || p == "exit-edge")
                                && let Some(answer) = deferred_answer.take()
                            {
                                // A live history reply is missing. The socket
                                // stays open and delivers the prompt answer.
                                send(answer);
                                continue;
                            }
                            if after == 0 && first_failures > 0 {
                                first_failures -= 1;
                                if prompt.is_some_and(|p| p == "exit-stalled") {
                                    send(reply(json!({"events":[],"hasMore":true})));
                                } else {
                                    send(
                                        json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"first page unavailable"}}),
                                    );
                                }
                                continue;
                            }
                            if after == 6
                                && prompt.is_some_and(|p| p == "exit-late" || p == "exit-slow")
                            {
                                let mut late = conn.try_clone().unwrap();
                                let result = reply(json!({"events": &events[6..]}));
                                std::thread::spawn(move || {
                                    std::thread::sleep(std::time::Duration::from_millis(3200));
                                    let _ = writeln!(late, "{result}");
                                });
                                continue;
                            }
                            if after == 6 && prompt.is_some_and(|p| p == "exit-steer") {
                                let now = std::time::Instant::now();
                                let ready = page_ready_at
                                    .get_or_insert(now + std::time::Duration::from_millis(100));
                                final_failures = usize::from(now < *ready);
                            }
                            if after == 6 && prompt.is_some_and(|p| p == "exit-drop") {
                                return;
                            }
                            if final_failures > 0 {
                                if after == 0 {
                                    let n = if let Some(n) = prompt
                                        .and_then(Value::as_str)
                                        .and_then(|p| p.strip_prefix("exit-draft-gap-"))
                                    {
                                        n.parse::<usize>().unwrap()
                                    } else if prompt.is_some_and(|p| p == "exit-quota-gap") {
                                        7
                                    } else {
                                        6
                                    };
                                    send(reply(json!({"events": &events[..n], "hasMore":true})));
                                } else {
                                    final_failures -= 1;
                                    send(
                                        json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"exit page unavailable"}}),
                                    );
                                    if let Some(answer) = deferred_answer.take() {
                                        send(answer);
                                    }
                                }
                                continue;
                            }
                            if hidden_tool > 0 {
                                match after {
                                    0 => {
                                        let more = events[0]["msg"]["promptId"] != "cancel-gap";
                                        send(reply(
                                            json!({"events": &events[..5], "hasMore":more}),
                                        ));
                                    }
                                    5 => {
                                        let more =
                                            !prompt.is_some_and(|p| p == "quiet-permission-gap");
                                        send(reply(
                                            json!({"events": &events[5..6], "hasMore":more}),
                                        ));
                                    }
                                    6 if hidden_tool > 1 => {
                                        hidden_tool -= 1;
                                        send(
                                            json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"unread tool page"}}),
                                        );
                                    }
                                    6 => {
                                        hidden_tool = 0;
                                        if prompt.is_some_and(|p| p == "silent-gap") {
                                            events.truncate(8);
                                            send(reply(json!({"events":&events[6..]})));
                                            deferred_answer = None;
                                            continue;
                                        }
                                        if prompt.is_some_and(|p| p == "progress-gap") {
                                            send(reply(json!({"events":&events[6..8]})));
                                            std::thread::sleep(Duration::from_millis(40));
                                        } else {
                                            send(reply(json!({"events":&events[6..]})));
                                        }
                                        send(deferred_answer.take().unwrap());
                                    }
                                    _ => unreachable!(),
                                }
                                continue;
                            }
                            // The live reader gets the first page, loses the
                            // second, then hears the prompt has completed.
                            if deferred_answer.is_some() && after == 0 {
                                send(reply(json!({"events": &events[..5], "hasMore": true})));
                                continue;
                            }
                            if let Some(answer) = deferred_answer.take() {
                                send(
                                    json!({"jsonrpc":"2.0","id":id,"error":{"code":-32000,"message":"page two unavailable"}}),
                                );
                                send(answer);
                                continue;
                            }
                            if req["params"]["sessionId"] == "paged" {
                                let seq = after + 1;
                                send(reply(json!({
                                    "events": [{"seq": seq, "at": 1, "dir":"in",
                                                "kind":"tool_call_update", "msg":{}}],
                                    "hasMore": seq < 3,
                                })));
                                continue;
                            }
                            let page: Vec<Value> = events
                                .iter()
                                .filter(|e| e["seq"].as_u64().unwrap() > after)
                                .cloned()
                                .collect();
                            send(reply(json!({"events": page})));
                        }
                        _ => send(reply(json!({}))),
                    }
                }
            });
        }
    });
}

#[test]
fn recovery_consumes_each_acpmux_page_before_requesting_the_next() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let mut seqs = Vec::new();
    port.visit_event_pages("paged", 0, None, &|| true, &mut |page| {
        seqs.extend(page.into_iter().map(|event| event.seq));
        let requested = requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r["method"] == "_acpmux/events")
            .count();
        assert_eq!(requested, seqs.len());
    })
    .unwrap();
    assert_eq!(seqs, [1, 2, 3]);
}

fn paged_start(dir: &std::path::Path, id: &str) -> TurnStart {
    TurnStart {
        key: "turn:paged".into(),
        prompt_id: id.into(),
        session: SessionSpec {
            name: id.into(),
            cwd: dir.join("session"),
            harness: "claude-sr".into(),
            policy: "approve-all".into(),
            ..Default::default()
        },
        blocks: turn_blocks("<chat>\n</chat>", &["what is x?".into()]),
        limit: Some(std::time::Duration::from_secs(10)),
        ..Default::default()
    }
}

#[test]
fn a_correction_does_not_cancel_a_hidden_tool_after_a_partial_read() {
    interrupt_during_a_gap(GapAction::Correct, None);
}

#[test]
fn a_quiet_tool_does_not_become_idle_in_a_gap_during_a_correction() {
    interrupt_during_a_gap(GapAction::Correct, Some(Duration::from_millis(150)));
}

#[test]
fn partial_live_delivery_retries_without_a_correction_or_another_notification() {
    interrupt_during_a_gap(GapAction::Watch, Some(Duration::from_millis(150)));
}

#[test]
fn an_approval_on_the_missing_page_cannot_trigger_an_idle_cancel() {
    interrupt_during_a_gap(GapAction::Approval, Some(Duration::from_millis(150)));
}

#[test]
fn explicit_stop_can_cancel_before_a_safety_read() {
    interrupt_during_a_gap(GapAction::Stop, None);
}

#[test]
fn explicit_stop_overrides_an_incomplete_safety_read() {
    interrupt_during_a_gap(GapAction::Escalate, None);
}

#[test]
fn a_first_read_error_does_not_expose_a_stale_approval_to_idle_cancel() {
    interrupt_during_a_gap(GapAction::Approved, Some(Duration::from_millis(150)));
}

#[test]
fn recovered_tool_progress_restarts_the_watchdog_before_the_answer() {
    interrupt_during_a_gap(GapAction::Progress, Some(Duration::from_millis(150)));
}

#[test]
fn a_safety_read_can_deliver_the_last_carried_result_without_another_signal() {
    check_carry("carry-last");
}

#[test]
fn a_carried_tool_error_on_a_recovered_page_cannot_repeat_work() {
    check_carry("carry-error");
}

#[test]
fn a_disconnect_during_the_receipt_keeps_the_session_until_the_exit_is_recovered() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("old.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket.clone(), None, Vec::new());
    connect(&port);
    // The existing connection still works. The replacement daemon
    // will only be reachable after the prompt worker returns.
    std::fs::rename(&socket, dir.path().join("old-renamed.sock")).unwrap();
    let chat = common::open_chat(&dir.path().join("chat"));
    let outcome = turn::run(
        &*port,
        &chat,
        &paged_start(dir.path(), "exit-drop"),
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
    );
    assert_eq!(
        outcome.error.as_deref(),
        Some(optchat_chief::acpmux::UNCONFIRMED)
    );
    assert!(
        requests
            .lock()
            .unwrap()
            .iter()
            .all(|r| r["method"] != "_acpmux/kill")
    );
    let orphan = outcome
        .orphan
        .expect("the unread session must survive the disconnect");
    assert_eq!(orphan.after, 6);
    assert_eq!(chat.status().messages, 2);
    let mut history = turn_events("exit-drop");
    streamed_exit(&mut history);
    history[6]["msg"]["params"]["update"]["_meta"] =
        json!({"terminal_output":{"terminal_id":"tc1","data":" after relaunch"}});
    let next = dir.path().join("new.sock");
    serve_with_history(
        UnixListener::bind(&next).unwrap(),
        requests.clone(),
        false,
        &["guarded-close"],
        history,
    );
    let restored = Acpmux::new(next, None, Vec::new());
    connect(&restored);
    turn::adopt_orphan(&*restored, &chat, &orphan, &|_| {}).unwrap();
    assert_eq!(chat.message(2).unwrap().1, "receipt QZ-318 after relaunch");
    let calls = requests.lock().unwrap();
    let close = calls
        .iter()
        .find(|r| r["method"] == "_acpmux/kill")
        .unwrap();
    assert_eq!(close["params"]["ifIdle"], true);
    assert!(close["params"]["expectRevision"].as_u64().unwrap() >= 7);
    assert_eq!(
        calls
            .iter()
            .filter(|r| r["method"] == "session/prompt")
            .count(),
        1
    );
    assert_eq!(
        calls
            .iter()
            .filter(|r| r["method"] == "_acpmux/kill")
            .count(),
        1
    );
}

#[test]
fn a_receipt_gap_cannot_kill_a_running_carried_command() {
    check_carry("carry-gapped");
}

#[test]
fn a_final_carried_result_precedes_an_unreadable_background_page() {
    check_carry("carry-final-gap");
}

#[test]
fn a_final_carried_result_after_the_prompt_answer_precedes_an_unreadable_background_page() {
    check_carry("carry-late-final-gap");
}

#[test]
fn a_moved_job_survives_an_unread_page_after_a_confirmed_foreground_result() {
    check_carry_move("carry-final-gap", true);
}

#[test]
fn a_confirmed_background_receipt_survives_an_unreadable_last_page() {
    check_carry("carry-report-final-gap");
}

fn check_carry(prompt: &str) {
    check_carry_move(prompt, false);
}

fn check_carry_move(prompt: &str, moved: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let interrupt = Interrupt::new();
    let mut start = paged_start(dir.path(), prompt);
    start.limit = Some(Duration::from_secs(12));
    // An eligible warm session must survive the gap and the correction.
    start.keep = prompt == "carry-gapped" || prompt.ends_with("final-gap");
    if moved {
        interrupt.set_moved_work();
    }
    if prompt.ends_with("final-gap") {
        start.limit = Some(Duration::from_secs(6));
    }
    let outcome = turn::run(
        &*port,
        &chat,
        &start,
        &interrupt,
        &|_| {},
        &|_, seq| {
            if prompt == "carry-last" && seq == 10 {
                interrupt.request_resumable();
            }
        },
        &optchat_chief::trace::Trace::off(),
    );
    let ordinary = prompt == "carry-report-final-gap";
    if prompt.ends_with("final-gap") {
        // Waiting on the first unseen page may itself be a report
        // or permission. The old expectation purged the journal there.
        assert!(
            outcome.kept.is_some(),
            "a missing tail needs its own reader"
        );
        assert!(outcome.drain_only, "this prompt must not be reused");
        if !ordinary && !moved {
            assert_eq!(outcome.kept.as_ref().unwrap().after, 15);
            assert!(outcome.no_replay);
        }
        if ordinary {
            assert_eq!(outcome.kept.as_ref().unwrap().after, 15);
            assert_eq!(outcome.follow_after, Some(15));
        }
        assert!(
            outcome
                .reply
                .as_deref()
                .unwrap_or_default()
                .ends_with("Complete in T2."),
            "{:?}",
            outcome.reply
        );
    }
    if prompt == "carry-error" {
        assert_eq!(outcome.stats.tools, 2);
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
    } else {
        assert_eq!(outcome.error, None);
    }
    let requests = requests.lock().unwrap();
    let reads: Vec<_> = requests
        .iter()
        .filter(|r| r["method"] == "_acpmux/events")
        .map(|r| r["params"]["afterSeq"].as_u64().unwrap())
        .collect();
    if prompt.ends_with("final-gap") {
        let through = if ordinary { 17 } else { 15 };
        assert!(reads.contains(&through), "{reads:?}");
        // Recovery cannot wait for a background approval after the
        // foreground has settled. Only the prompt's final-read retries
        // may reread that page, never a carry watchdog.
        assert!(
            reads.iter().filter(|&&seq| seq == through).count() <= 4,
            "{reads:?}"
        );
        assert!(
            !requests.iter().any(|r| r["method"] == "_acpmux/kill"),
            "a waiting harness cannot be purged before its missing receipt"
        );
        assert_eq!(
            requests
                .iter()
                .filter(|r| r["method"] == "session/prompt")
                .count(),
            1
        );
    } else if prompt == "carry-error" {
        assert_eq!(reads, [0, 10, 12, 12]);
    } else if prompt == "carry-gapped" {
        assert_eq!(reads, [0, 11, 11, 11, 11, 11, 11, 11, 11]);
        assert_eq!(outcome.stats.tools, 2);
        assert!(outcome.kept.is_some());
        assert!(requests.iter().all(|r| r["method"] != "_acpmux/kill"));
    } else {
        assert_eq!(reads, [0, 10, 11, 12, 12]);
    }
    assert!(!requests.iter().any(|r| r["method"] == "session/cancel"));
}

#[test]
fn explicit_stop_is_delivered_before_fetching_another_page() {
    interrupt_during_a_gap(GapAction::StopBetweenPages, None);
}

#[test]
fn a_missing_exit_page_followed_by_complete_silence_never_replays_a_tool() {
    interrupt_during_a_gap(GapAction::Silent, Some(Duration::from_millis(150)));
}

#[derive(Clone, Copy, PartialEq)]
enum GapAction {
    Silent,
    StopBetweenPages,
    Approved,
    Progress,
    Watch,
    Approval,
    Correct,
    Stop,
    Escalate,
}

fn interrupt_during_a_gap(action: GapAction, idle_limit: Option<Duration>) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let interrupt = Interrupt::new();
    let prompt = match action {
        GapAction::StopBetweenPages => "stop-page-gap",
        GapAction::Approved => "quiet-permission-gap",
        GapAction::Progress => "progress-gap",
        GapAction::Silent => "silent-gap",
        GapAction::Watch => "watch-gap",
        GapAction::Approval => "permission-gap",
        _ => "cancel-gap",
    };
    let mut start = paged_start(dir.path(), prompt);
    start.idle_limit = idle_limit;
    let outcome = turn::run(
        &*port,
        &chat,
        &start,
        &interrupt,
        &|line| {
            if action == GapAction::Escalate && line.contains("unread tool page") {
                interrupt.request_hard();
            }
        },
        &|_, seq| {
            if seq == 6 && action == GapAction::Approved {
                interrupt.request_resumable();
            }
            if seq == 5 {
                match action {
                    GapAction::Watch
                    | GapAction::Approval
                    | GapAction::Progress
                    | GapAction::Silent
                    | GapAction::Approved => {}
                    GapAction::Stop | GapAction::StopBetweenPages => interrupt.request_hard(),
                    GapAction::Correct | GapAction::Escalate => interrupt.request_resumable(),
                }
            }
        },
        &optchat_chief::trace::Trace::off(),
    );
    let outcome = turn::run_after_capacity_waits(
        outcome,
        &start,
        &interrupt,
        &|_| {},
        &optchat_chief::trace::Trace::off(),
        |_| panic!("unexpected replay of the original command"),
    );
    let requests = requests.lock().unwrap();
    assert_eq!(
        requests
            .iter()
            .filter(|r| r["method"] == "session/prompt")
            .count(),
        1
    );
    let cancel = requests
        .iter()
        .position(|r| r["method"] == "session/cancel");
    let reads: Vec<_> = requests
        .iter()
        .enumerate()
        .filter(|(_, r)| r["method"] == "_acpmux/events" && r["params"]["afterSeq"] == 6)
        .map(|(i, _)| i)
        .collect();
    if action == GapAction::Silent {
        assert!(cancel.is_some());
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
        assert!(chat.status().messages >= 4);
    } else if action == GapAction::StopBetweenPages {
        let sent = cancel.expect("Stop reaches the harness");
        assert!(
            requests[..sent]
                .iter()
                .all(|r| r["method"] != "_acpmux/events" || r["params"]["afterSeq"] == 0)
        );
    } else if action == GapAction::Stop {
        assert!(cancel.is_some() && reads.is_empty());
    } else if action == GapAction::Escalate {
        // The prompt response can cause another read after cancellation.
        let sent = cancel.expect("Stop reaches the harness");
        assert_eq!(reads.iter().filter(|&&i| i < sent).count(), 1);
    } else {
        assert_eq!(cancel, None, "a partial read does not prove tool safety");
        assert_eq!(outcome.error, None);
        assert_eq!(reads.len(), 5, "recover even without new notifications");
        let expected = match action {
            GapAction::Approval | GapAction::Approved => 4,
            GapAction::Progress => 5,
            _ => 6,
        };
        assert_eq!(chat.status().messages, expected);
    }
}

#[test]
fn live_catch_up_persists_page_one_before_a_failed_second_page_then_resumes() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let start = paged_start(dir.path(), "paged-live");
    let page_one = std::cell::Cell::new(false);
    let outcome = turn::run(
        &*port,
        &chat,
        &start,
        &Interrupt::new(),
        &|_| {},
        &|session, seq| {
            if seq == 5 {
                assert_eq!(optchat_chief::state::folded(&chat, session), 5);
                assert_eq!(chat.status().messages, 2);
                page_one.set(true);
            }
        },
        &optchat_chief::trace::Trace::off(),
    );
    assert!(page_one.get(), "first page must survive a failed next page");
    assert_eq!(outcome.error, None);
    assert_eq!(outcome.reply.as_deref(), Some("x is 1."));
    assert_eq!(chat.status().messages, 4);
    assert_eq!(chat.message(2).unwrap().1, "x holds 1");
    let cursors: Vec<_> = requests
        .lock()
        .unwrap()
        .iter()
        .filter(|r| r["method"] == "_acpmux/events")
        .map(|r| r["params"]["afterSeq"].as_u64().unwrap())
        .collect();
    assert!(cursors.starts_with(&[0, 5, 5]), "{cursors:?}");
}

#[test]
fn a_steered_reply_survives_a_missing_final_page_and_a_busy_retirement() {
    for end in 4..=10 {
        recover_interrupted_draft(end, end, false, true);
    }
}

#[test]
fn a_steered_reply_survives_a_busy_retirement_after_the_first_corrected_token() {
    recover_interrupted_draft(6, 9, false, true);
}

#[test]
fn a_steered_reply_survives_a_complete_tail_on_the_first_reconnect() {
    recover_interrupted_draft(6, 7, false, false);
}

#[test]
fn a_steered_draft_is_saved_once_if_the_session_is_gone() {
    recover_interrupted_draft(6, 7, true, true);
    recover_interrupted_draft(6, 9, true, true);
}

fn recover_interrupted_draft(first: usize, resumed: usize, gone: bool, busy: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let prompt = format!("exit-draft-gap-{first}");
    let start = paged_start(dir.path(), &prompt);
    let outcome = turn::run(
        &*port,
        &chat,
        &start,
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
    );
    let orphan = outcome
        .orphan
        .as_ref()
        .expect("must retain missing reply page");
    let other = common::FakeAgents::new(common::default_script());
    let events = interrupted_reply_events(&prompt);
    other.append_events(&orphan.session, events[..resumed].to_vec());
    let adopt = || turn::adopt_orphan(&*other, &chat, orphan, &|_| {});
    assert_eq!(outcome.reply, None);
    if busy {
        other.inner.lock().unwrap().conditional_busy = true;
        assert!(adopt().unwrap_err().contains("still active"));
        assert!(adopt().unwrap_err().contains("still active"));
        other.inner.lock().unwrap().conditional_busy = false;
    }
    if gone {
        other.inner.lock().unwrap().events_error = Some("events: no session matches s-1".into());
    } else {
        other.append_events(&orphan.session, events[resumed..].to_vec());
    }
    adopt().unwrap();
    for key in ["fold-reply", "fold-draft"] {
        let key = format!("{key}/{}", orphan.session);
        assert!(chat.state(&key).unwrap().is_none(), "{key}");
    }
    let texts: Vec<_> = (0..chat.status().messages)
        .map(|i| chat.message(i).unwrap().1)
        .collect();
    if gone && resumed == 9 {
        assert_eq!(texts, ["draft old tail", "ans"]);
    } else if gone {
        assert_eq!(texts, ["draft old tail"]);
    } else {
        assert_eq!(texts, ["draft old tail", "answer"]);
    }
    assert_eq!(
        requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r["method"] == "session/prompt")
            .count(),
        1
    );
}

#[test]
fn a_receipt_arriving_first_still_recovers_the_terminal_exit() {
    check_exit_page("exit-once");
}

#[test]
fn a_missing_exit_page_retries_both_before_and_after_the_receipt() {
    check_exit_page("exit-twice");
}

#[test]
fn a_permanently_missing_exit_page_cannot_replay_the_command() {
    check_exit_page("exit-never");
}

#[test]
fn a_final_gap_after_a_partial_page_still_accepts_a_late_exit() {
    check_exit_page("exit-pending");
}

#[test]
fn a_soft_correction_does_not_consume_the_exit_page_backoff() {
    check_exit_page("exit-steer");
}

#[test]
fn the_exit_page_in_the_first_final_read_respects_the_turn_deadline() {
    check_exit_page("exit-late");
}

#[test]
fn the_first_exit_page_can_be_the_only_read_that_fails() {
    check_exit_page("exit-first");
}

#[test]
fn an_empty_exit_page_with_more_history_is_not_success() {
    check_exit_page("exit-stalled");
}

#[test]
fn an_unreadable_first_exit_page_never_replays_a_retryable_error() {
    check_exit_page("exit-unknown");
}

#[test]
fn a_slow_exit_page_within_the_receipt_budget_is_recovered() {
    check_exit_page("exit-slow");
}

#[test]
fn a_retryable_error_after_exit_page_recovery_must_not_repeat_the_tool() {
    check_exit_page("exit-reset");
}

#[test]
fn a_stalled_live_read_cannot_hide_an_exit_page_until_the_turn_limit() {
    check_exit_page("exit-busy");
}

#[test]
fn a_queued_receipt_at_expiry_still_collects_the_exit_page() {
    check_exit_page("exit-edge");
}

#[test]
fn expiry_still_collects_the_exit_page_with_a_separate_cleanup_budget() {
    check_exit_page("exit-deadline");
}

#[test]
fn an_acknowledged_soft_cancel_survives_a_failed_final_exit_page() {
    check_exit_page("exit-cancelled");
}

#[test]
fn a_failed_initial_checkpoint_cannot_leave_a_phantom_running_turn() {
    start_failure(true);
}

#[test]
fn a_failed_initial_prompt_cannot_leave_a_phantom_running_turn() {
    start_failure(false);
}

fn start_failure(checkpoint: bool) {
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(common::default_script());
    let chat = common::open_chat(&dir.path().join("chat"));
    if checkpoint {
        let db = rusqlite::Connection::open(chat.db_path()).unwrap();
        db.execute_batch("CREATE TRIGGER fail_cursor BEFORE INSERT ON state WHEN NEW.key LIKE 'fold/%' BEGIN SELECT RAISE(FAIL, 'cursor write failed'); END;").unwrap();
    } else {
        agents
            .inner
            .lock()
            .unwrap()
            .prompt_errors_once
            .push_back("prompt transport failed".into());
    }
    let statuses = std::cell::RefCell::new(Vec::new());
    let outcome = turn::run_with_drafts(
        &*agents,
        &chat,
        &paged_start(dir.path(), "startup"),
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
        &|_| {},
        &|update| {
            if let Some(status) = update.run.get("status").and_then(Value::as_str) {
                statuses.borrow_mut().push(status.to_owned());
            }
        },
        &|_| {},
    );
    let failure = outcome.error.expect("the start failed");
    let inner = agents.inner.lock().unwrap();
    assert!(inner.prompts.is_empty());
    assert_eq!(inner.ended.len(), 1);
    if checkpoint {
        assert!(
            chat.status()
                .fatal
                .as_deref()
                .is_some_and(|e| e.contains("cursor write failed"))
        );
        assert!(
            !failure.contains("cursor write failed") && failure.contains("save"),
            "{failure}"
        );
        assert!(statuses.borrow().is_empty());
    } else {
        assert_eq!(failure, "prompt transport failed");
        assert_eq!(*statuses.borrow(), ["running", "failed"]);
    }
}

#[test]
fn a_failed_receipt_write_must_still_check_the_live_harness() {
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            common::update(
                "agent_message_chunk",
                json!({"content":{"type":"text","text":"untrusted"}}),
            ),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
        ]
    }));
    let chat = common::open_chat(&dir.path().join("chat"));
    let db = rusqlite::Connection::open(chat.db_path()).unwrap();
    db.execute_batch("CREATE TRIGGER fail_receipt BEFORE INSERT ON messages BEGIN SELECT RAISE(FAIL, 'receipt write failed'); END;").unwrap();
    let outcome = turn::run(
        &*agents,
        &chat,
        &paged_start(dir.path(), "failed-write"),
        &Interrupt::new(),
        &|_| {},
        &|_, _| {
            agents.inner.lock().unwrap().session_harness = Some("unknown-harness".into());
        },
        &optchat_chief::trace::Trace::off(),
    );
    assert!(outcome.orphan.is_some(), "{:?}", outcome.error);
    assert_eq!(
        outcome.error.as_deref(),
        Some(optchat_chief::acpmux::UNCONFIRMED)
    );
    assert!(outcome.refused);
    assert_eq!(outcome.reply, None);
}

#[test]
fn a_recovered_tool_preserves_a_confirmed_limit_and_its_reset_time() {
    check_exit_page("exit-quota");
    check_exit_page("exit-direct-limit");
}

#[test]
fn a_recovered_tool_reports_a_confirmed_upstream_error_without_replay() {
    check_exit_page("exit-provider");
}

#[test]
fn a_recovered_tool_followed_by_a_real_turn_error_cannot_be_replayed() {
    check_exit_page("exit-error");
}

#[test]
fn a_slow_live_page_still_allows_a_correction() {
    check_exit_page("live-slow");
}

#[test]
fn a_permanent_live_gap_is_bounded_without_cancelling_unseen_work() {
    check_exit_page("live-outage");
}

#[test]
fn done_first_stop_cancels_before_draining_and_preserves_a_complete_exit_receipt() {
    check_exit_page("exit-hard");
}

fn check_exit_page(prompt: &str) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let interrupt = Interrupt::new();
    let mut start = paged_start(dir.path(), prompt);
    if prompt == "live-outage" {
        start.idle_limit = Some(Duration::from_millis(60));
        start.limit = Some(Duration::from_secs(15));
    } else if prompt == "live-slow" {
        start.limit = Some(Duration::from_secs(14));
    } else if prompt == "exit-late" {
        start.limit = Some(std::time::Duration::from_secs(1));
    } else if prompt == "exit-deadline" {
        start.limit = Some(Duration::from_millis(350));
    } else if prompt == "exit-edge" {
        start.limit = Some(Duration::from_secs(1));
    } else if prompt == "exit-busy" {
        start.limit = Some(Duration::from_secs(6));
    }
    let outcome = turn::run(
        &*port,
        &chat,
        &start,
        &interrupt,
        &|_| {},
        &|_, seq| {
            if prompt == "exit-hard" && seq == 6 {
                interrupt.request_hard();
            }
            if (matches!(prompt, "exit-steer" | "exit-cancelled") && seq == 6)
                || (prompt == "live-slow" && seq == 0)
            {
                interrupt.request_resumable();
            }
        },
        &optchat_chief::trace::Trace::off(),
    );
    if prompt == "exit-hard" {
        if let Some(orphan) = outcome.orphan.as_ref() {
            assert!(orphan.owner_stopped);
            turn::adopt_orphan(&*port, &chat, orphan, &|_| {}).unwrap();
        }
        let calls = requests.lock().unwrap();
        let kill = calls
            .iter()
            .position(|r| r["method"] == "_acpmux/kill")
            .unwrap();
        let read = calls[..kill]
            .iter()
            .position(|r| r["method"] == "_acpmux/events" && r["params"]["afterSeq"] == 6)
            .expect("must collect command exit before purge");
        assert!(
            calls[..read]
                .iter()
                .any(|r| r["method"] == "session/cancel")
        );
        assert_eq!(
            calls
                .iter()
                .filter(|r| r["method"] == "session/prompt")
                .count(),
            1
        );
        let receipts = (0..chat.status().messages)
            .filter(|i| chat.message(*i as u64).unwrap().1 == "receipt QZ-318")
            .count();
        assert_eq!(receipts, 1);
        return;
    }
    let requests = requests.lock().unwrap();
    assert_eq!(
        requests
            .iter()
            .filter(|r| r["method"] == "session/prompt")
            .count(),
        1
    );
    let reads: Vec<_> = requests
        .iter()
        .filter(|r| r["method"] == "_acpmux/events")
        .map(|r| r["params"]["afterSeq"].as_u64().unwrap())
        .collect();
    if prompt == "live-outage" {
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
        assert!(outcome.orphan.is_some());
        assert!(outcome.kept.is_none());
        assert!(requests.iter().all(|r| r["method"] != "session/cancel"));
        return;
    }
    if prompt == "live-slow" {
        assert!(outcome.cancelled, "{:?}", outcome.error);
        assert!(requests.iter().any(|r| r["method"] == "session/cancel"));
        return;
    }
    if prompt == "exit-pending" {
        let orphan = outcome.orphan.as_ref().expect("missing exit page");
        assert!(requests.iter().all(|r| r["method"] != "_acpmux/kill"));
        assert!(outcome.no_replay);
        assert_eq!(chat.status().messages, 2);
        let other = common::FakeAgents::new(common::default_script());
        let mut events = turn_events(prompt);
        streamed_exit(&mut events);
        other.append_events(&orphan.session, events);
        turn::adopt_orphan(&*other, &chat, orphan, &|_| {}).unwrap();
        let log: Vec<_> = (0..chat.status().messages)
            .map(|i| chat.message(i).unwrap().1)
            .filter(|text| text.contains("QZ-318"))
            .collect();
        assert_eq!(log, ["receipt QZ-318"]);
        assert!(
            chat.state(&format!("fold-partial/{}", orphan.session))
                .unwrap()
                .is_none()
        );
        return;
    }
    if matches!(prompt, "exit-cancelled" | "exit-never" | "exit-late") {
        // Failure to read an exit cannot justify purging it. Preserve
        // this preview across the gap, then simulate a replacement
        // daemon which authoritatively reports that the session is gone.
        let orphan = outcome.orphan.as_ref().expect("retain the missing exit");
        assert!(requests.iter().all(|r| r["method"] != "_acpmux/kill"));
        let staged = chat
            .state(&format!("fold-partial/{}", orphan.session))
            .unwrap()
            .unwrap();
        assert!(staged.contains("receipt QZ-318") && staged.contains("incomplete"));
        let other = common::FakeAgents::new(common::default_script());
        other.inner.lock().unwrap().events_error =
            Some("events: no session matches this id".into());
        for _ in 0..2 {
            turn::adopt_orphan(&*other, &chat, orphan, &|_| {}).unwrap();
        }
        assert_eq!(chat.status().messages, 3);
    }
    if prompt == "exit-cancelled" {
        assert!(outcome.cancelled, "{:?}", outcome.error);
        assert!(outcome.kept.is_none());
        assert!(interrupt.keeps_session());
        assert!(chat.message(2).unwrap().1.contains("receipt QZ-318"));
        return;
    }
    if prompt == "exit-deadline" {
        assert_eq!(reads, [0]);
        assert_eq!(chat.message(2).unwrap().1, "receipt QZ-318");
        assert!(
            outcome
                .error
                .as_deref()
                .is_some_and(|e| e.contains("past its limit"))
        );
        return;
    }
    if matches!(prompt, "exit-busy" | "exit-edge") {
        assert_eq!(reads, [0, 0]);
        assert_eq!(outcome.error, None);
        assert_eq!(chat.message(2).unwrap().1, "receipt QZ-318");
        return;
    }
    if prompt == "exit-quota-gap" {
        assert!(outcome.no_replay);
        assert!(outcome.kept.is_none());
        let error = outcome.error.unwrap();
        assert!(error.contains(WEEKLY), "{error}");
        assert!(
            error.contains(optchat_chief::acpmux::UNCONFIRMED),
            "{error}"
        );
        return;
    }
    if prompt == "exit-reset" || exit_failure(prompt).is_some() {
        assert_eq!(reads, [0, 0]);
        assert_eq!(chat.message(1).unwrap().1, "receipt QZ-318");
        assert!(outcome.no_replay);
        if !matches!(prompt, "exit-reset" | "exit-error") {
            assert_eq!(outcome.error.as_deref(), exit_failure(prompt));
            return;
        }
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
        return;
    }
    if prompt == "exit-unknown" {
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
        assert_eq!(reads, [0, 0, 0, 0]);
        return;
    }
    if matches!(prompt, "exit-first" | "exit-stalled") {
        assert_eq!(outcome.error, None);
        assert_eq!(outcome.reply.as_deref(), Some("x is 1."));
        assert_eq!(chat.message(2).unwrap().1, "receipt QZ-318");
        assert_eq!(reads, [0, 0]);
        return;
    }
    if matches!(prompt, "exit-never" | "exit-late") {
        assert_eq!(chat.status().messages, 3);
        let (kind, text) = chat.message(2).unwrap();
        assert_eq!(kind.as_str(), "echo");
        assert!(
            text.starts_with("receipt QZ-318") && text.contains("incomplete"),
            "{text}"
        );
    }
    if prompt == "exit-late" {
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
        assert_eq!(reads, [0, 6]);
    } else if prompt == "exit-never" {
        assert_eq!(
            outcome.error.as_deref(),
            Some(optchat_chief::acpmux::UNCONFIRMED)
        );
        assert!((3..=5).contains(&reads.len()), "{reads:?}");
    } else {
        assert_eq!(outcome.error, None);
        assert_eq!(outcome.reply.as_deref(), Some("x is 1."));
        assert_eq!(chat.status().messages, 4);
        assert_eq!(chat.message(2).unwrap().1, "receipt QZ-318");
        if prompt == "exit-slow" {
            assert_eq!(reads, [0, 6]);
        } else if prompt == "exit-steer" {
            assert!((3..=5).contains(&reads.len()), "{reads:?}");
        } else {
            assert_eq!(reads.len(), if prompt == "exit-twice" { 4 } else { 3 });
        }
    }
    assert_eq!(reads[0], 0);
    assert!(reads[1..].iter().all(|&after| after == 6), "{reads:?}");
}

#[test]
fn a_turn_over_the_acpmux_wire() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );

    let acpmux = Acpmux::new(socket, None, Vec::new());
    let (tx, rx) = channel();
    let sink_tx = Mutex::new(tx);
    acpmux.spawn_link(
        Arc::new(move |e| sink_tx.lock().unwrap().send(e).unwrap()),
        Arc::new(|_: &str| {}),
    );
    let mut seen = Vec::new();
    while !seen.iter().any(|e| matches!(e, AgentEvent::Up(_))) {
        seen.push(rx.recv_timeout(common::WAIT).unwrap());
    }
    assert!(
        seen.iter()
            .any(|e| matches!(e, AgentEvent::SessionChanged(s) if s.session_id == "c9")),
        "session_changed reaches the brain"
    );
    while !seen
        .iter()
        .any(|e| matches!(e, AgentEvent::BackgroundTurn { .. }))
    {
        seen.push(rx.recv_timeout(common::WAIT).unwrap());
    }
    assert!(
        seen.iter().any(
            |e| matches!(e, AgentEvent::BackgroundTurn { session_id, state, origin: Some(tool),.. }
            if session_id == "kept-1" && state == "ended" && tool == "original-bash")
        ),
        "a background turn's end in an idle session reaches the brain"
    );
    assert!(seen.iter().any(
        |e| matches!(e, AgentEvent::Up(list) if list.len() == 1 && list[0].session_id == "old")
    ));

    let chat = common::open_chat(&dir.path().join("chat"));
    let start = TurnStart {
        system_prompt: None,
        key: "turn:optchat:0".into(),
        prompt_id: "optchat:0".into(),
        session: SessionSpec {
            name: "optchat-0".into(),
            cwd: dir.path().join("session"),
            harness: "claude-sr".into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: None,
            tags: Default::default(),
            env: Default::default(),
            fast: false,
            peer: None,
            stop_condition: None,
        },
        blocks: turn_blocks("<chat>\n</chat>", &["what is x?".into()]),
        limit: None,
        idle_limit: None,
        ..Default::default()
    };
    let outcome = turn::run(
        &*acpmux,
        &chat,
        &start,
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
    );
    assert_eq!(outcome.reply.as_deref(), Some("x is 1."));
    assert_eq!(outcome.error, None);
    let log: Vec<(String, String)> = (0..chat.status().messages)
        .map(|i| {
            let (k, t) = chat.message(i).unwrap();
            (k.as_str().to_owned(), t)
        })
        .collect();
    assert_eq!(
        log,
        vec![
            ("talk".to_string(), "Reading.".to_string()),
            ("tool".to_string(), "Read {\"path\":\"x\"}".to_string()),
            ("echo".to_string(), "x holds 1".to_string()),
            ("talk".to_string(), "x is 1.".to_string()),
        ]
    );
    let requests = requests.lock().unwrap();
    let find = |m: &str| requests.iter().find(|r| r["method"] == m).cloned().unwrap();
    let new = find("session/new");
    assert_eq!(new["params"]["cwd"], json!(dir.path().join("session")));
    assert_eq!(
        new["params"]["_meta"]["acpmux"],
        json!({"name": "optchat-0", "harness": "claude-sr", "policy": "approve-all", "tags": {"priority": "interactive"}})
    );
    let prompt = find("session/prompt");
    assert_eq!(prompt["params"]["sessionId"], "s-1");
    assert_eq!(prompt["params"]["_meta"]["acpmux"]["promptId"], "optchat:0");
    assert_eq!(prompt["params"]["prompt"][2]["text"], "what is x?");
    assert_eq!(
        find("_acpmux/kill")["params"],
        json!({"sessionId": "s-1", "purge": true})
    );
}

fn connect(acpmux: &Arc<Acpmux>) {
    let (tx, rx) = channel();
    let sink_tx = Mutex::new(tx);
    acpmux.spawn_link(
        Arc::new(move |e| {
            let _ = sink_tx.lock().unwrap().send(e);
        }),
        Arc::new(|_: &str| {}),
    );
    loop {
        if matches!(rx.recv_timeout(common::WAIT).unwrap(), AgentEvent::Up(_)) {
            return;
        }
    }
}

#[test]
fn retiring_an_unverified_session_keeps_the_journal_until_read() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    acpmux.stop_preserving_history("s-1").unwrap();
    acpmux.events("s-1", 0).unwrap();
    acpmux.end_session("s-1").unwrap();
    let relevant: Vec<_> = requests
        .lock()
        .unwrap()
        .iter()
        .filter(|r| r["params"]["sessionId"] == "s-1")
        .map(|r| (r["method"].clone(), r["params"]["purge"].clone()))
        .collect();
    assert_eq!(
        relevant,
        vec![
            (json!("_acpmux/kill"), json!(false)),
            (json!("_acpmux/events"), Value::Null),
            (json!("_acpmux/kill"), json!(true)),
        ]
    );
}

fn compactor_preset() -> Preset {
    Preset {
        name: "optchat-compact-1a2b3c4d".into(),
        harness: "claude-sr".into(),
        env: [(
            "CLAUDE_CONFIG_DIR".to_owned(),
            "/h/optchat/compactor-claude".to_owned(),
        )]
        .into(),
        args: vec!["--tools".into(), "".into()],
        system_prompt: None,
    }
}

fn compactor_session(dir: &std::path::Path) -> SessionSpec {
    SessionSpec {
        name: "optchat-compact-1a2b3c4d-0-0".into(),
        cwd: dir.to_owned(),
        harness: "claude-sr".into(),
        policy: "deny-all".into(),
        model: Some("claude-sonnet-5-5".into()),
        effort: None,
        preset: Some("optchat-compact-1a2b3c4d".into()),
        tags: Default::default(),
        env: Default::default(),
        fast: false,
        peer: None,
        stop_condition: None,
    }
}

// Audit round 3, M1: a session that names a preset never starts without it
// (no fallback to the user's ~/.claude).
#[test]
fn a_session_that_requires_a_preset_refuses_to_start_without_it() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(UnixListener::bind(&socket).unwrap(), requests.clone(), true);
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let error = acpmux
        .new_session(&compactor_session(dir.path()))
        .unwrap_err();
    assert!(error.contains("preset"), "{error}");
    assert!(
        !requests
            .lock()
            .unwrap()
            .iter()
            .any(|r| r["method"] == "session/new"),
        "no session/new without the preset"
    );
}

#[test]
fn a_required_preset_is_installed_and_named_in_session_new() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    assert_eq!(
        acpmux.new_session(&compactor_session(dir.path())),
        Ok("s-1".into())
    );
    let requests = requests.lock().unwrap();
    let preset = requests
        .iter()
        .find(|r| r["method"] == "_acpmux/presets")
        .unwrap();
    assert_eq!(preset["params"]["name"], "optchat-compact-1a2b3c4d");
    assert_eq!(
        preset["params"]["set"]["env"]["CLAUDE_CONFIG_DIR"],
        "/h/optchat/compactor-claude"
    );
    let new = requests
        .iter()
        .find(|r| r["method"] == "session/new")
        .unwrap();
    assert_eq!(
        new["params"]["_meta"]["acpmux"]["preset"],
        "optchat-compact-1a2b3c4d"
    );
    assert!(new["params"]["_meta"]["acpmux"].get("effort").is_none());
}

// The compactor's cached layout needs preset args: a daemon that refuses the
// key still gets the preset (without args), and the port says args are off,
// so the compactor keeps the old layout.
#[test]
fn preset_args_are_sent_and_feature_detected() {
    for old in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        let requests = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            requests.clone(),
            false,
            if old { &["args"] } else { &[] },
        );
        let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
        connect(&acpmux);
        assert_eq!(acpmux.preset_args("optchat-compact-1a2b3c4d"), !old);
        assert_eq!(
            acpmux.new_session(&compactor_session(dir.path())),
            Ok("s-1".into()),
            "the preset is installed either way"
        );
        let requests = requests.lock().unwrap();
        let sets: Vec<&Value> = requests
            .iter()
            .filter(|r| r["method"] == "_acpmux/presets")
            .collect();
        assert_eq!(sets[0]["params"]["set"]["args"], json!(["--tools", ""]));
        if old {
            assert_eq!(sets.len(), 2, "installed again without args");
            assert!(sets[1]["params"]["set"].get("args").is_none());
        } else {
            assert_eq!(sets.len(), 1);
        }
    }
}

// The cached layout needs the preset `systemPrompt` (acpmux writes the text
// into its own preset directory and checks its sha256 at every session
// start): it is sent at install and replaced by `set_system_prompt`; a
// daemon that refuses the key still gets the preset (without it), and the
// port says so, so the turns and the compactor keep the old layout.
#[test]
fn a_preset_system_prompt_is_installed_replaced_and_feature_detected() {
    let cases: [(&'static [&'static str], bool, bool); 3] = [
        (&[], true, true),
        (&["systemPrompt"], false, true),
        (&["args", "systemPrompt"], false, false),
    ];
    for (unknown, prompt, args) in cases {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        let requests = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            requests.clone(),
            false,
            unknown,
        );
        let preset = Preset {
            system_prompt: Some("seed".into()),
            ..compactor_preset()
        };
        let acpmux = Acpmux::new(socket, None, vec![preset]);
        connect(&acpmux);
        let name = "optchat-compact-1a2b3c4d";
        assert_eq!(acpmux.system_prompt(name), prompt, "{unknown:?}");
        assert_eq!(acpmux.preset_args(name), args, "{unknown:?}");
        {
            let requests = requests.lock().unwrap();
            let first = requests
                .iter()
                .find(|r| r["method"] == "_acpmux/presets")
                .unwrap();
            assert_eq!(first["params"]["set"]["systemPrompt"], "seed");
        }
        let set = acpmux.set_system_prompt(name, "HEAD of the view");
        if prompt {
            assert_eq!(set, Ok(()));
            let requests = requests.lock().unwrap();
            let last = requests
                .iter()
                .rfind(|r| r["method"] == "_acpmux/presets")
                .unwrap();
            assert_eq!(
                last["params"],
                json!({"name": name, "set": {"systemPrompt": "HEAD of the view"}})
            );
        } else {
            assert!(set.is_err(), "{unknown:?}");
        }
        assert_eq!(
            acpmux.new_session(&compactor_session(dir.path())),
            Ok("s-1".into()),
            "the preset is installed either way"
        );
    }
}

// The durable-sessions lead excludes the Chief's own sessions by tag: a
// session with tags gets them right after session/new (`_acpmux/tag`); a
// session without (a child) sends none.
#[test]
fn session_tags_are_set_right_after_session_new() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let tags = optchat_chief::acpmux::chief_tags("1a2b3c4d", "compactor");
    let spec = SessionSpec {
        tags: tags.clone(),
        ..compactor_session(dir.path())
    };
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    assert_eq!(
        acpmux.new_session(&compactor_session(dir.path())),
        Ok("s-1".into())
    );
    let requests = requests.lock().unwrap();
    let methods: Vec<&str> = requests
        .iter()
        .map(|r| r["method"].as_str().unwrap())
        .filter(|m| *m == "session/new" || *m == "_acpmux/tag")
        .collect();
    assert_eq!(methods, vec!["session/new", "_acpmux/tag", "session/new"]);
    let tag = requests
        .iter()
        .find(|r| r["method"] == "_acpmux/tag")
        .unwrap();
    assert_eq!(
        tag["params"],
        json!({"sessionId": "s-1", "set": {"cmux.chief": "1a2b3c4d", "cmux.chief.role": "compactor"}})
    );
}

/// At start the host reads acpmux's harness metadata on a connection of its
/// own (`_acpmux/harnesses`), the source of every harness family.
#[test]
fn query_harnesses_reads_the_daemons_harness_metadata() {
    use optchat_chief::acpmux::{Family, harness_family, query_harnesses};
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let methods = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = methods.clone();
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let mut out = conn.try_clone().unwrap();
            for line in BufReader::new(conn).lines() {
                let Ok(line) = line else { break };
                let req: Value = serde_json::from_str(&line).unwrap();
                let method = req["method"].as_str().unwrap().to_owned();
                seen.lock().unwrap().push(method.clone());
                let result = match method.as_str() {
                    "_acpmux/harnesses" => json!({"harnesses": {
                        "claude-sr": {"kind": "claude-stdio", "argv": ["sr", "claude", "proxy"], "family": "claude"},
                        "codex": {"argv": ["/x/codex-acp"], "family": "codex"},
                    }, "defaultHarness": "claude-sr"}),
                    _ => json!({}),
                };
                writeln!(
                    out,
                    "{}",
                    json!({"jsonrpc": "2.0", "id": req["id"], "result": result})
                )
                .unwrap();
            }
        }
    });
    let answer = query_harnesses(&socket, &|_: &str| {}).unwrap();
    assert_eq!(harness_family(&answer, "codex"), Ok(Family::Codex));
    assert_eq!(harness_family(&answer, "claude-sr"), Ok(Family::Claude));
    assert_eq!(
        *methods.lock().unwrap(),
        vec!["initialize".to_owned(), "_acpmux/harnesses".to_owned()]
    );
}

#[test]
fn selected_peer_catalog_and_login_reads_require_the_matching_machine_marker() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);

    for peer in ["missing-marker", "wrong-marker"] {
        assert!(
            acpmux.harness_catalog_on(Some(peer)).is_err(),
            "accepted {peer} catalog"
        );
        assert!(
            acpmux.harness_health_on(Some(peer)).is_err(),
            "accepted {peer} logins"
        );
    }
    let catalog = acpmux.harness_catalog_on(Some("mini")).unwrap();
    assert_eq!(catalog["peer"], "mini");
    assert_eq!(catalog["harnesses"], common::catalog()["harnesses"]);
    assert_eq!(
        acpmux.harness_health_on(Some("mini")).unwrap(),
        json!({"peer": "mini", "harnesses": []})
    );
    assert_eq!(acpmux.harness_catalog_on(None).unwrap(), common::catalog());
    assert_eq!(
        acpmux.harness_health_on(None).unwrap(),
        json!({"harnesses": []})
    );

    let requests = requests.lock().unwrap();
    for method in ["_acpmux/harnesses", "_acpmux/harness/health"] {
        let params: Vec<&Value> = requests
            .iter()
            .filter(|request| request["method"] == method)
            .map(|request| &request["params"])
            .collect();
        assert_eq!(
            params,
            vec![
                &json!({"_meta": {"acpmux": {"peer": "missing-marker"}}}),
                &json!({"_meta": {"acpmux": {"peer": "wrong-marker"}}}),
                &json!({"_meta": {"acpmux": {"peer": "mini"}}}),
                &json!({}),
            ]
        );
    }
}

/// Parity items 4 and 7 over the wire: the next turn's session is hinted to
/// acpmux's pool (`_acpmux/prewarm`), and a message is steered into a
/// running turn (a steered `session/prompt` with `steerOnly`).
#[test]
fn prewarm_and_steer_go_over_the_wire() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let name = compactor_preset().name;
    assert_eq!(acpmux.prewarm("claude-sr", Some(&name), dir.path()), Ok(()));
    let text = |t: &str| vec![json!({"type": "text", "text": t})];
    assert_eq!(
        acpmux.steer("s-1", text("also this"), "optchat-steer:k:1"),
        Ok(())
    );
    assert!(
        acpmux
            .steer("s-1", text("refuse"), "optchat-steer:k:2")
            .is_err()
    );
    let requests = requests.lock().unwrap();
    let prewarm = requests
        .iter()
        .find(|r| r["method"] == "_acpmux/prewarm")
        .expect("a prewarm hint");
    assert_eq!(
        prewarm["params"],
        json!({"harness": "claude-sr", "preset": name, "cwd": dir.path()})
    );
    let steer = requests
        .iter()
        .find(|r| r["method"] == "session/prompt")
        .expect("a steer");
    assert_eq!(steer["params"]["sessionId"], "s-1");
    assert_eq!(
        steer["params"]["_meta"]["acpmux"],
        json!({"promptId": "optchat-steer:k:1", "steer": true, "steerOnly": true})
    );
}

/// Chief fast eval `acp` (eval_acp.rs): a steer sent now (the Chief's tell) carries
/// `steerNow`, so acpmux stops the agent's step for it as the pane's Send now does; a plain steer
/// (another subagent's message) does not.
#[test]
fn a_steer_sent_now_carries_steer_now_over_the_wire() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let text = |t: &str| vec![json!({"type": "text", "text": t})];
    assert_eq!(
        acpmux.steer_now("s-1", text("now"), "optchat-tell:a1:1"),
        Ok(())
    );
    assert_eq!(
        acpmux.steer("s-1", text("later"), "optchat-fyi:a1:2"),
        Ok(())
    );
    let requests = requests.lock().unwrap();
    let metas: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/prompt")
        .map(|r| &r["params"]["_meta"]["acpmux"])
        .collect();
    assert_eq!(
        metas,
        vec![
            &json!({"promptId": "optchat-tell:a1:1", "steer": true, "steerOnly": true, "steerNow": true}),
            &json!({"promptId": "optchat-fyi:a1:2", "steer": true, "steerOnly": true}),
        ]
    );
}

#[test]
fn codex_fast_uses_the_value_the_session_offers() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![]);
    connect(&acpmux);
    for harness in ["codex-app-server", "codex-acp", "codex-old", "legacy"] {
        let spec = SessionSpec {
            name: format!("fast-{harness}"),
            cwd: dir.path().to_owned(),
            harness: harness.into(),
            fast: true,
            policy: "deny-all".into(),
            ..Default::default()
        };
        acpmux.new_session(&spec).unwrap();
        acpmux
            .new_session(&SessionSpec {
                fast: false,
                ..spec
            })
            .unwrap();
    }
    let requests = requests.lock().unwrap();
    let speeds: Vec<_> = requests
        .iter()
        .filter(|r| {
            r["method"] == "session/set_config_option" && r["params"]["configId"] == "fast-mode"
        })
        .map(|r| r["params"]["value"].as_str().unwrap())
        .collect();
    assert_eq!(speeds, ["priority", "fast", "on", "on"]);
}

#[test]
fn completed_exit_replay_cannot_republish_a_flushed_partial() {
    close_mixed_results(false);
}

#[test]
fn a_late_exit_supersedes_a_preview_when_a_live_close_fails() {
    close_mixed_results(true);
}

fn close_mixed_results(late_exit: bool) {
    let dir = tempfile::tempdir().unwrap();
    let chat = common::open_chat(&dir.path().join("chat"));
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            common::update(
                "tool_call",
                json!({"toolCallId":"a","title":"Bash","rawInput":{"command":"first"}}),
            ),
            common::update(
                "tool_call_update",
                json!({"toolCallId":"a","status":"completed","rawOutput":{"exit_code":0},
            "_meta":{"terminal_output":{"terminal_id":"a","data":"alpha-81"}}}),
            ),
            common::update(
                "tool_call",
                json!({"toolCallId":"b","title":"Bash","rawInput":{"command":"second"}}),
            ),
            common::update(
                "tool_call_update",
                json!({"toolCallId":"b","status":"in_progress",
            "_meta":{"terminal_output":{"terminal_id":"b","data":"beta-82"}}}),
            ),
        ]
    }));
    agents.inner.lock().unwrap().end_error = Some("simulated failed close".into());
    let outcome = turn::run(
        &*agents,
        &chat,
        &paged_start(dir.path(), "mixed"),
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
    );
    let before = chat.status().messages;
    assert!(!chat.message(before - 1).unwrap().1.contains("beta-82"));
    assert!(chat.state("fold-terminal/s1").unwrap().is_some());
    assert!(
        chat.state("fold-partial/s1")
            .unwrap()
            .unwrap()
            .contains("beta-82")
    );
    if late_exit {
        agents.append_events(
            "s1",
            vec![common::update(
                "tool_call_update",
                json!({"toolCallId":"b","status":"completed","rawOutput":{"exit_code":0}}),
            )],
        );
    }
    agents.inner.lock().unwrap().end_error = None;
    let orphan = outcome.orphan.expect("lost the failed close");
    turn::adopt_orphan(&*agents, &chat, &orphan, &|_| {}).unwrap();
    assert_eq!(chat.status().messages, before + 1);
    let all = (0..chat.status().messages)
        .map(|i| chat.message(i).unwrap().1)
        .collect::<Vec<_>>()
        .join("\n");
    assert!(!all.contains("exit_code"), "{all}");
    assert_eq!(all.contains("incomplete"), !late_exit, "{all}");
    assert_eq!(all.matches("beta-82").count(), 1, "{all}");
    assert_eq!(all.matches("alpha-81").count(), 1, "{all}");
    assert!(chat.state("fold-terminal/s1").unwrap().is_none());
    assert!(chat.state("fold-partial/s1").unwrap().is_none());
}

#[test]
fn a_final_gap_keeps_a_confirmed_usage_limit_without_repeating_work() {
    check_exit_page("exit-quota-gap");
}

#[test]
fn a_queued_successor_invalidates_the_cancellation_read() {
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            common::update(
                "tool_call",
                json!({"toolCallId":"a","title":"Bash","status":"in_progress"}),
            ),
            common::update(
                "tool_call_update",
                json!({"toolCallId":"a","status":"completed"}),
            ),
        ]
    }));
    agents.hold(true);
    let interrupt = Interrupt::new();
    let seen = Mutex::new(None);
    let chat = common::open_chat(&dir.path().join("chat"));
    let outcome = turn::run(
        &*agents,
        &chat,
        &paged_start(dir.path(), "queued-successor"),
        &interrupt,
        &|_| {},
        &|id, seq| match seq {
            0 => interrupt.request_resumable(),
            // The next tool is now in the log and its notification is in
            // the queue while the older snapshot is being committed.
            3 => agents.push_events(
                id,
                vec![common::update(
                    "tool_call",
                    json!({"toolCallId":"b","title":"Bash","status":"in_progress"}),
                )],
            ),
            4 => {
                *seen.lock().unwrap() = Some(agents.inner.lock().unwrap().cancels.len());
                agents.push_events(
                    id,
                    vec![common::update(
                        "tool_call_update",
                        json!({"toolCallId":"b","status":"completed"}),
                    )],
                );
            }
            _ => {}
        },
        &optchat_chief::trace::Trace::off(),
    );
    assert_eq!(*seen.lock().unwrap(), Some(0), "cancelled before folding B");
    assert!(outcome.cancelled, "{:?}", outcome.error);
    assert_eq!(agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn streaming_prose_cannot_starve_a_correction() {
    use optchat_chief::acpmux::TurnSignal;
    let dir = tempfile::tempdir().unwrap();
    let chunk = || {
        common::update(
            "agent_message_chunk",
            json!({"content":{"type":"text","text":"a"}}),
        )
    };
    let agents = common::FakeAgents::new(Box::new(move |_, _| {
        vec![json!({"dir":"mux","kind":"turn_started","msg":{}}), chunk()]
    }));
    agents.hold(true);
    let interrupt = Interrupt::new();
    let chat = common::open_chat(&dir.path().join("chat"));
    let outcome = turn::run(
        &*agents,
        &chat,
        &paged_start(dir.path(), "stream"),
        &interrupt,
        &|_| {},
        &|id, seq| {
            if seq == 0 {
                interrupt.request_resumable();
            } else if agents.inner.lock().unwrap().cancels.is_empty() {
                if seq < 20 {
                    // Every history response commits just as another token arrives.
                    agents.append_events(id, vec![chunk()]);
                    agents.inner.lock().unwrap().signals[id]
                        .send(TurnSignal::Streamed)
                        .unwrap();
                } else {
                    agents.hold(false);
                }
            }
        },
        &optchat_chief::trace::Trace::off(),
    );
    let a = agents.inner.lock().unwrap();
    assert!(
        a.events["s1"].len() < 20,
        "correction waited for the whole reply"
    );
    assert!(outcome.cancelled, "{:?}", outcome.error);
    assert_eq!(a.prompts.len(), 1);
}

#[test]
fn a_stopped_orphan_preserves_a_confirmed_exit_before_a_failed_successor() {
    orphan_page_gap(true);
}

#[test]
fn a_running_orphan_preserves_a_confirmed_exit_before_a_failed_successor() {
    orphan_page_gap(false);
}

fn orphan_page_gap(stopped: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    let mut events = turn_events("stop-page");
    streamed_exit(&mut events);
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        events,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    chat.put_state(&[
        ("fold-terminal/s-1".into(), Some("4".into())),
        (
            "fold-partial/s-1".into(),
            Some(json!(["old preview"]).to_string()),
        ),
    ])
    .unwrap();
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 6,
        owner_stopped: stopped,
    };
    let result = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
    // A complete exit is durable. The failed successor could hold
    // another tool exit or answer, even after the owner pressed Stop.
    assert!(result.is_err());
    assert_eq!(chat.status().messages, 1);
    assert_eq!(chat.message(0).unwrap().1, "receipt QZ-318");
    assert!(chat.state("fold-partial/s-1").unwrap().is_none());
    let calls = requests.lock().unwrap();
    assert!(!calls.iter().any(|r| r["method"] == "_acpmux/kill"));
    assert_eq!(
        calls.iter().any(|r| r["method"] == "session/cancel"),
        stopped
    );
    let reads: Vec<_> = calls
        .iter()
        .filter(|r| r["method"] == "_acpmux/events")
        .map(|r| r["params"]["afterSeq"].as_u64().unwrap())
        .collect();
    assert_eq!(reads, [4, 7]);
}

#[test]
fn a_clean_handoff_after_a_carried_tool_cannot_replay_a_command() {
    use optchat_chief::acpmux::TurnSignal;
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            json!({"dir":"mux","kind":"turn_end","msg":{}}),
            json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed","carriedTo":{"turnId":"t2"}}}),
            json!({"dir":"mux","kind":"turn_started","msg":{"carried":["optchat-steer:x:1"]}}),
        ]
    }));
    let start = paged_start(dir.path(), "moved");
    let interrupt = Interrupt::new();
    let trace = optchat_chief::trace::Trace::off();
    let chat = common::open_chat(&dir.path().join("chat"));
    let outcome = turn::run(
        &*agents,
        &chat,
        &start,
        &interrupt,
        &|msg| {
            if msg.contains("following it") {
                agents.append_events("s1", vec![
                common::update("tool_call",json!({"toolCallId":"x","title":"Bash","rawInput":{"command":"apply"}})),
                common::update("tool_call_update",json!({"toolCallId":"x","status":"completed","rawOutput":{"stdout":"done"}})),
                json!({"dir":"mux","kind":"turn_error","msg":{"error":"connection error"}}),
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"failed","error":"connection error"}}),
            ]);
                let tx = agents.inner.lock().unwrap().signals["s1"].clone();
                tx.send(TurnSignal::Handoff).unwrap();
                tx.send(TurnSignal::Noted).unwrap();
            }
        },
        &|_, _| {},
        &trace,
    );
    assert!(outcome.reply.is_none());
    assert_eq!(outcome.stats.tools, 1);
    assert!(outcome.no_replay, "{:?}", outcome.error);
    turn::run_after_capacity_waits(outcome, &start, &interrupt, &|_| {}, &trace, |_| {
        panic!("unexpected replay")
    });
    assert_eq!(agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn a_healthy_idle_timeout_after_a_completed_tool_never_reissues_the_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            common::update(
                "tool_call",
                json!({"toolCallId":"x","title":"Bash","rawInput":{"command":"apply"}}),
            ),
            common::update(
                "tool_call_update",
                json!({"toolCallId":"x","status":"completed","rawOutput":{"stdout":"done"}}),
            ),
        ]
    }));
    agents.hold(true);
    let mut start = paged_start(dir.path(), "idle-after-build");
    start.idle_limit = Some(Duration::from_millis(60));
    let interrupt = Interrupt::new();
    let trace = optchat_chief::trace::Trace::off();
    let chat = common::open_chat(&dir.path().join("chat"));
    let outcome = turn::run(
        &*agents,
        &chat,
        &start,
        &interrupt,
        &|_| {},
        &|_, _| {},
        &trace,
    );
    assert_eq!(outcome.stats.tools, 1);
    assert!(outcome.no_replay, "{:?}", outcome.error);
    turn::run_after_capacity_waits(outcome, &start, &interrupt, &|_| {}, &trace, |_| {
        panic!("unexpected replay")
    });
    assert_eq!(agents.inner.lock().unwrap().prompts.len(), 1);
}

#[test]
fn a_moved_report_can_retire_only_an_idle_session_at_the_revision_read() {
    for guarded in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("guard.sock");
        let calls = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            calls.clone(),
            false,
            if guarded { &["guarded-close"] } else { &[] },
        );
        let port = Acpmux::new(socket, None, Vec::new());
        connect(&port);
        if guarded {
            assert!(!port.end_moved_if_idle("busy-shell", 91).unwrap());
            assert!(port.end_moved_if_idle("finished-shell", 103).unwrap());
        } else {
            assert!(port.end_moved_if_idle("unaware", 91).is_err());
        }
        let calls = calls.lock().unwrap();
        let kills: Vec<_> = calls
            .iter()
            .filter(|c| c["method"] == "_acpmux/kill")
            .map(|c| c["params"].clone())
            .collect();
        if guarded {
            assert_eq!(
                kills,
                [
                    json!({"sessionId":"busy-shell","purge":true,"ifIdle":true,"expectRevision":91}),
                    json!({"sessionId":"finished-shell","purge":true,"ifIdle":true,"expectRevision":103}),
                ]
            );
        } else {
            assert!(kills.is_empty());
        }
    }
}

#[test]
fn a_moved_report_record_is_authoritative_even_if_the_rpc_timed_out() {
    for keep in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let agents = common::FakeAgents::new(Box::new(|_, _| {
            vec![
                json!({"dir":"mux","kind":"turn_started","msg":{}}),
                json!({"dir":"mux","kind":"process_update","msg":{"process":{"origin":"user_backgrounded","toolCallId":"t1","state":"running"}}}),
                json!({"dir":"mux","kind":"turn_end","msg":{}}),
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
            ]
        }));
        let mut start = paged_start(dir.path(), "move-timeout");
        start.keep = keep;
        let chat = common::open_chat(&dir.path().join("chat"));
        let interrupt = Interrupt::new();
        interrupt.ask_move();
        interrupt.answer_move(false);
        let result = turn::run(
            &*agents,
            &chat,
            &start,
            &interrupt,
            &|_| {},
            &|_, _| {},
            &optchat_chief::trace::Trace::off(),
        );
        assert!(
            agents.inner.lock().unwrap().ended.is_empty(),
            "the RPC can be lost after acpmux moved the shell"
        );
        assert!(result.no_replay);
        assert!(result.drain_only);
        assert_eq!(result.kept.unwrap().after, 1);
    }
}

#[test]
fn a_permission_must_not_idle_a_different_tool_that_has_written_output() {
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        vec![
            json!({"dir":"mux","kind":"turn_started","msg":{}}),
            common::update(
                "tool_call",
                json!({"toolCallId":"one","title":"Bash","status":"in_progress","rawInput":{"command":"deploy"}}),
            ),
            common::update(
                "tool_call_update",
                json!({"toolCallId":"one","status":"in_progress","_meta":{"terminal_output":{"terminal_id":"one","data":"already published"}}}),
            ),
            common::update(
                "tool_call",
                json!({"toolCallId":"two","title":"Bash","status":"pending"}),
            ),
            json!({"dir":"mux","kind":"permission_request","msg":{"permissionId":"p2","request":{"toolCall":{"toolCallId":"two"}}}}),
        ]
    }));
    agents.hold(true);
    let mut start = paged_start(dir.path(), "permission-and-running");
    start.idle_limit = Some(Duration::from_millis(60));
    let chat = common::open_chat(&dir.path().join("chat"));
    let interrupt = Interrupt::new();
    let outcome = std::thread::scope(|scope| {
        let worker = scope.spawn(|| {
            turn::run(
                &*agents,
                &chat,
                &start,
                &interrupt,
                &|_| {},
                &|_, _| {},
                &optchat_chief::trace::Trace::off(),
            )
        });
        let deadline = std::time::Instant::now() + common::WAIT;
        while agents.inner.lock().unwrap().prompts.is_empty() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(1));
        }
        std::thread::sleep(Duration::from_millis(250));
        agents.append_events(
            "s1",
            vec![
                common::update(
                    "tool_call_update",
                    json!({"toolCallId":"one","status":"completed","rawOutput":{"exit_code":0}}),
                ),
                json!({"dir":"mux","kind":"turn_end","msg":{}}),
                json!({"dir":"mux","kind":"turn_result","msg":{"status":"completed"}}),
            ],
        );
        agents.hold(false);
        agents.release();
        worker.join().unwrap()
    });
    assert!(
        agents.inner.lock().unwrap().cancels.is_empty(),
        "premature idle cancellation"
    );
    assert!(outcome.no_replay);
}

#[test]
fn a_moved_report_reconnect_subscribes_before_the_first_empty_read() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &["resume-only"],
    );
    let port = Acpmux::new(socket, None, Vec::new());
    let (tx, rx) = channel();
    port.spawn_link(
        Arc::new(move |e| {
            let _ = tx.send(e);
        }),
        Arc::new(|_: &str| {}),
    );
    while !matches!(rx.recv_timeout(common::WAIT).unwrap(), AgentEvent::Up(_)) {}
    for _ in 0..2 {
        port.visit_event_pages("saved", 11, None, &|| true, &mut |p| assert!(p.is_empty()))
            .unwrap();
        loop {
            let event = rx
                .recv_timeout(Duration::from_secs(2))
                .expect("missed the new completion after the empty catch-up");
            if matches!(event,AgentEvent::BackgroundTurn{session_id,seq:12,..} if session_id=="saved")
            {
                break;
            }
        }
    }
    let calls = requests.lock().unwrap();
    assert_eq!(
        calls
            .iter()
            .filter(|c| c["method"] == "session/resume")
            .count(),
        1
    );
    assert!(calls.iter().all(|c| c["method"] != "session/prompt"));
}

#[test]
fn a_final_gap_on_a_live_socket_does_not_erase_the_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &["guarded-close"],
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let outcome = turn::run(
        &*port,
        &chat,
        &paged_start(dir.path(), "exit-after-adoption"),
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
    );
    assert_eq!(
        outcome.error.as_deref(),
        Some(optchat_chief::acpmux::UNCONFIRMED)
    );
    assert!(
        requests
            .lock()
            .unwrap()
            .iter()
            .all(|r| r["method"] != "_acpmux/kill")
    );
    let orphan = outcome
        .orphan
        .expect("connected history needs another read");
    turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).unwrap();
    assert_eq!(
        (0..chat.status().messages)
            .filter(|&i| chat.message(i).unwrap().1 == "receipt QZ-318")
            .count(),
        1
    );
    let calls = requests.lock().unwrap();
    let close = calls
        .iter()
        .find(|r| r["method"] == "_acpmux/kill")
        .unwrap();
    assert_eq!(close["params"]["ifIdle"], true);
    assert!(close["params"]["expectRevision"].as_u64().unwrap() >= 7);
    assert_eq!(
        calls
            .iter()
            .filter(|r| r["method"] == "session/prompt")
            .count(),
        1
    );
    assert_eq!(
        calls
            .iter()
            .filter(|r| r["method"] == "_acpmux/kill")
            .count(),
        1
    );
}

#[test]
fn an_unconfirmed_receipt_on_an_open_daemon_does_not_purge_a_live_command() {
    for count in [6, 5, 4] {
        let dir = tempfile::tempdir().unwrap();
        let agents = common::FakeAgents::new(Box::new(move |_, _| {
            let mut events = turn_events("exit-gap");
            streamed_exit(&mut events);
            events.truncate(count);
            events
        }));
        let chat = common::open_chat(&dir.path().join("chat"));
        agents.inner.lock().unwrap().answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
        let outcome = turn::run(
            &*agents,
            &chat,
            &paged_start(dir.path(), "open-unconfirmed"),
            &Interrupt::new(),
            &|_| {},
            &move |_, _| {},
            &optchat_chief::trace::Trace::off(),
        );
        assert!(
            agents.inner.lock().unwrap().ended.is_empty(),
            "killed an unresolved command"
        );
        assert!(outcome.no_replay && outcome.orphan.is_some());
        if count == 6 {
            assert!(chat.state("fold-terminal/s1").unwrap().is_some());
        }
    }
}

#[test]
fn an_adopted_session_on_an_older_daemon_must_not_receive_a_blind_purge() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("old.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    let mut history = turn_events("exit-gap");
    streamed_exit(&mut history);
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        history,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "saved".into(),
        after: 0,
        owner_stopped: false,
    };
    let err = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).unwrap_err();
    assert!(
        err.contains("conditional session close unavailable"),
        "{err}"
    );
    assert!(
        requests
            .lock()
            .unwrap()
            .iter()
            .all(|r| r["method"] != "_acpmux/kill")
    );
    assert_eq!(chat.message(2).unwrap().1, "receipt QZ-318");
}

#[test]
fn an_adopted_steer_is_bound_to_the_exact_running_prompt_or_stays_local() {
    for (features, enabled) in [
        (&["prompt-steer"][..], true),
        (&["prompt-stop"][..], false),
        (&["text-only"][..], false),
        (&[][..], false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("link.sock");
        let calls = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            calls.clone(),
            false,
            features,
        );
        let port = Acpmux::new(socket, None, Vec::new());
        connect(&port);
        let blocks = vec![json!({"type":"text","text":"my correction"})];
        let call = port.start_targeted_steer("s-1", blocks, "correction", "owner-31");
        assert_eq!(call.and_then(|reply| reply()).is_ok(), enabled);
        let calls = calls.lock().unwrap();
        let sent: Vec<_> = calls
            .iter()
            .filter(|r| r["method"] == "session/prompt")
            .collect();
        assert_eq!(sent.len(), usize::from(enabled));
        if let Some(call) = sent.first() {
            assert_eq!(
                call["params"]["_meta"]["acpmux"],
                json!({"promptId":"correction","steer":true,"steerOnly":true,"ifRunningPromptId":"owner-31"})
            );
        }
    }
}

#[test]
fn an_adopted_stop_never_cancels_the_whole_session_for_a_reused_prompt() {
    for (features, enabled) in [
        (&["prompt-stop"][..], true),
        (&["text-only"][..], false),
        (&["guarded-close"][..], false),
        (&[][..], false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("link.sock");
        let calls = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            calls.clone(),
            false,
            features,
        );
        let port = Acpmux::new(socket, None, Vec::new());
        connect(&port);
        assert_eq!(port.stop_admitted("adopted", "owner-31").is_ok(), enabled);
        let calls = calls.lock().unwrap();
        let cancels: Vec<_> = calls
            .iter()
            .filter(|c| c["method"] == "session/cancel")
            .collect();
        assert_eq!(cancels.len(), usize::from(enabled));
        if let Some(req) = cancels.first() {
            assert_eq!(
                req["params"],
                json!({"sessionId":"adopted","_meta":{"acpmux":{"ifRunningPromptId":"owner-31"}}})
            );
        }
        assert!(!calls.iter().any(|c| c["method"] == "_acpmux/kill"));
    }
}

#[test]
fn an_adopted_text_interrupt_never_falls_back_to_a_plain_cancel() {
    for (features, enabled) in [
        (&["text-only"][..], true),
        (&["guarded-close"][..], false),
        (&[][..], false),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("link.sock");
        let calls = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            calls.clone(),
            false,
            features,
        );
        let port = Acpmux::new(socket, None, Vec::new());
        connect(&port);
        port.interrupt_text("adopted", 874).unwrap();
        let calls = calls.lock().unwrap();
        let cancels: Vec<_> = calls
            .iter()
            .filter(|c| c["method"] == "session/cancel")
            .collect();
        assert_eq!(cancels.len(), usize::from(enabled));
        if let Some(req) = cancels.first() {
            assert_eq!(
                req["params"],
                json!({"sessionId":"adopted","_meta":{"acpmux":{"ifTextAtRevision":874}}})
            );
        }
        assert!(!calls.iter().any(|c| c["method"] == "_acpmux/kill"));
    }
}

#[test]
fn an_adopted_live_receiver_fences_a_command_after_its_last_snapshot() {
    for idle in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("adopt.sock");
        let calls = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            calls.clone(),
            false,
            &["text-only"],
        );
        let port = Acpmux::new(socket, None, Vec::new());
        connect(&port);
        let chat = common::open_chat(&dir.path().join("chat"));
        let interrupt = Interrupt::new();
        let mut start = paged_start(dir.path(), "interrupt-text");
        if idle {
            start.idle_limit = Some(Duration::from_millis(80));
        }
        let result = turn::run(
            &*port,
            &chat,
            &start,
            &interrupt,
            &|_| {},
            &|_, seq| {
                if seq == 4 && !idle {
                    interrupt.request_resumable();
                }
            },
            &optchat_chief::trace::Trace::off(),
        );
        let calls = calls.lock().unwrap();
        let stops: Vec<_> = calls
            .iter()
            .filter(|r| r["method"] == "session/cancel")
            .collect();
        assert_eq!(stops.len(), 1, "idle={idle}");
        assert_eq!(
            stops[0]["params"]["_meta"]["acpmux"]["ifTextAtRevision"], 4,
            "idle={idle}"
        );
        assert!(result.no_replay);
    }
}

#[test]
fn an_adopted_session_only_recognizes_retained_work_at_the_observed_revision() {
    use optchat_chief::acpmux::Retirement;
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("adopt.sock");
    let calls = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        calls,
        false,
        &["guarded-close"],
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    for what in [
        "process",
        "subagent",
        "unstored",
        "tool_call",
        "turn",
        "queued",
        "permission",
        "unadopted_host",
        "starting",
        "moving",
        "other",
        "stale",
    ] {
        let id = format!("work-{what}");
        let expected = if matches!(what, "process" | "subagent" | "unstored") {
            Retirement::Retained
        } else {
            Retirement::Busy
        };
        assert_eq!(port.retire_session(&id, 55).unwrap(), expected, "{what}");
        assert_eq!(port.retire_session(&id, 54).unwrap(), Retirement::Busy);
        assert!(!port.end_moved_if_idle(&id, 55).unwrap());
    }
}

#[test]
fn a_slow_adoption_resumes_the_same_pages_without_blocking_stop_or_losing_the_exit() {
    slow_adoption(true);
}

#[test]
fn a_slow_adoption_closes_an_idle_turn_only_after_both_pages() {
    slow_adoption(false);
}

fn slow_adoption(owner_stopped: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    let mut events = turn_events("orphan-slow");
    streamed_exit(&mut events);
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &["guarded-close"],
        events,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped,
    };
    let start = std::time::Instant::now();
    loop {
        let pass = std::time::Instant::now();
        let result = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
        assert!(
            pass.elapsed() < Duration::from_millis(2900),
            "the brain was blocked for {:?}",
            pass.elapsed()
        );
        if result.is_ok() {
            break;
        }
        let calls = requests.lock().unwrap();
        assert!(
            !calls.iter().any(|r| r["method"] == "_acpmux/kill"),
            "lost history on an unfinished read"
        );
        drop(calls);
        assert!(start.elapsed() < Duration::from_secs(12), "{result:?}");
        std::thread::sleep(Duration::from_millis(100));
    }
    let calls = requests.lock().unwrap();
    let reads: Vec<_> = calls
        .iter()
        .filter(|r| r["method"] == "_acpmux/events")
        .map(|r| r["params"]["afterSeq"].as_u64().unwrap())
        .collect();
    assert_eq!(reads, [0, 6]);
    assert_eq!(
        calls
            .iter()
            .filter(|r| r["method"] == "session/cancel")
            .count(),
        usize::from(owner_stopped)
    );
    assert!(calls.iter().any(|r| r["method"] == "_acpmux/kill"));
    let messages: Vec<_> = (0..chat.status().messages)
        .map(|i| chat.message(i).unwrap().1)
        .collect();
    assert_eq!(
        messages
            .iter()
            .filter(|t| t.as_str() == "receipt QZ-318")
            .count(),
        1,
        "{messages:?}"
    );
    assert_eq!(
        messages.iter().filter(|t| t.as_str() == "x is 1.").count(),
        1,
        "{messages:?}"
    );
}

#[test]
fn stop_after_an_outage_must_recheck_a_slow_snapshot_before_purge() {
    stale_drain(true);
}

#[test]
fn stop_after_a_successful_cancel_needs_the_exit_that_landed_while_reading() {
    stale_drain(false);
}

fn stale_drain(outage: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    let mut events = turn_events("stale-drain");
    streamed_exit(&mut events);
    let last = events.last().unwrap()["seq"].clone();
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        if outage {
            &["guarded-close", "stale-drain", "cancel-outage"]
        } else {
            &["guarded-close", "stale-drain"]
        },
        events,
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: true,
    };
    let start = std::time::Instant::now();
    loop {
        let result = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
        if result.is_ok() {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(6), "{result:?}");
        std::thread::sleep(Duration::from_millis(80));
    }
    let messages: Vec<_> = (0..chat.status().messages)
        .map(|i| chat.message(i).unwrap().1)
        .collect();
    assert_eq!(
        messages
            .iter()
            .filter(|s| s.as_str() == "receipt QZ-318")
            .count(),
        1,
        "{messages:?}"
    );
    let calls = requests.lock().unwrap();
    let closes: Vec<_> = calls
        .iter()
        .filter(|r| r["method"] == "_acpmux/kill")
        .collect();
    assert!(closes.iter().all(|r| r["params"]["ifIdle"] == true));
    assert_eq!(closes.last().unwrap()["params"]["expectRevision"], last);
    if outage {
        assert_eq!(
            calls
                .iter()
                .filter(|r| r["method"] == "session/cancel")
                .count(),
            2
        );
    }
}

#[test]
fn a_slow_legacy_stop_recheck_survives_the_next_drain() {
    recover_stop_without_a_purge(false);
}

#[test]
fn a_verified_closed_session_finishes_even_when_nobody_can_cancel() {
    recover_stop_without_a_purge(true);
}

fn recover_stop_without_a_purge(closed: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        if closed {
            &["legacy-stop", "closed-stop"]
        } else {
            &["legacy-stop"]
        },
        turn_events("legacy-stop"),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: true,
    };
    let start = std::time::Instant::now();
    loop {
        let result = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
        if closed && result.is_ok() {
            break;
        }
        if !closed
            && result.as_ref().err().map(String::as_str)
                == Some("conditional session close unavailable")
        {
            break;
        }
        assert!(start.elapsed() < Duration::from_secs(4), "{result:?}");
        std::thread::sleep(Duration::from_millis(100));
    }
    let calls = requests.lock().unwrap();
    assert!(calls.iter().all(|r| r["method"] != "_acpmux/kill"));
    let texts: Vec<_> = (0..chat.status().messages)
        .map(|i| chat.message(i).unwrap().1)
        .collect();
    assert_eq!(
        texts.iter().filter(|s| s.as_str() == "x is 1.").count(),
        1,
        "{texts:?}"
    );
}

#[test]
fn an_empty_ack_before_adoption_must_not_disable_stop_for_the_whole_link() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &["guarded-close", "early-stop"],
        turn_events("early-stop"),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: true,
    };
    assert!(turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).is_err());
    turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).unwrap();
    assert_eq!(
        requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r["method"] == "session/cancel")
            .count(),
        2
    );
}

#[test]
fn a_placed_port_must_also_rearm_stop_after_an_empty_ack() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &["guarded-close", "early-stop"],
        turn_events("early-stop"),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let port = optchat_chief::placed_agents::PlacedPort::new(
        port,
        common::FakeAgents::new(Box::new(|_, _| Vec::new())),
        std::collections::HashSet::from(["subagent".into()]),
    );
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: true,
    };
    assert!(turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).is_err());
    turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).unwrap();
    assert_eq!(
        requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r["method"] == "session/cancel")
            .count(),
        2
    );
}

#[test]
fn a_failed_journal_cannot_hide_a_command_running_after_an_empty_stop_ack() {
    for status in ["running", "waiting"] {
        stop_after_empty_ack(status);
    }
}

fn stop_after_empty_ack(status: &str) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        if status == "running" {
            &["guarded-close", "broken-journal", "running"]
        } else {
            &["guarded-close", "broken-journal", "waiting"]
        },
        turn_events("early-stop"),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: true,
    };
    assert!(turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).is_err());
    assert!(turn::adopt_orphan(&*port, &chat, &orphan, &|_| {}).is_err());
    assert_eq!(
        requests
            .lock()
            .unwrap()
            .iter()
            .filter(|r| r["method"] == "session/cancel")
            .count(),
        2
    );
}

#[test]
fn an_unconfirmed_live_owner_stop_preserves_the_only_draft_until_retirement() {
    let dir = tempfile::tempdir().unwrap();
    let agents = common::FakeAgents::new(Box::new(|_, _| {
        turn_events("open-draft").into_iter().take(3).collect()
    }));
    {
        let mut a = agents.inner.lock().unwrap();
        a.answer_error = Some(optchat_chief::acpmux::UNCONFIRMED.into());
        a.ignore_cancels = usize::MAX;
        a.session_status.insert("s1".into(), "running".into());
    }
    let chat = common::open_chat(&dir.path().join("chat"));
    let interrupt = Interrupt::new();
    let outcome = turn::run(
        &*agents,
        &chat,
        &paged_start(dir.path(), "unconfirmed-stop"),
        &interrupt,
        &|_| {},
        &|_, seq| {
            if seq > 0 {
                interrupt.request_hard();
            }
        },
        &optchat_chief::trace::Trace::off(),
    );
    assert!(
        agents.inner.lock().unwrap().ended.is_empty(),
        "unconditionally purged the live journal"
    );
    let orphan = outcome.orphan.unwrap();
    assert!(orphan.owner_stopped);
    assert!(turn::adopt_orphan(&*agents, &chat, &orphan, &|_| {}).is_err());
    assert_eq!(
        chat.state("fold-draft/s1").unwrap().as_deref(),
        Some("Reading.")
    );
    agents
        .inner
        .lock()
        .unwrap()
        .session_status
        .insert("s1".into(), "idle".into());
    turn::adopt_orphan(&*agents, &chat, &orphan, &|_| {}).unwrap();
    let texts: Vec<_> = (0..chat.status().messages)
        .map(|i| chat.message(i).unwrap().1)
        .collect();
    assert_eq!(
        texts.iter().filter(|s| s.as_str() == "Reading.").count(),
        1,
        "{texts:?}"
    );
}

#[test]
fn a_pi_warning_slow_catalog_does_not_block_the_brain_or_erase_the_staged_answer() {
    slow_catalog(false)
}

#[test]
fn a_pi_warning_slow_catalog_resumes_after_the_chief_moves() {
    slow_catalog(true)
}

fn slow_catalog(placed: bool) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &["slow-catalog", "guarded-close"],
        Vec::new(),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let port: Arc<dyn AgentPort> = if placed {
        optchat_chief::placed_agents::PlacedPort::new(
            port,
            common::FakeAgents::new(Box::new(|_, _| Vec::new())),
            std::collections::HashSet::from(["subagent".into()]),
        )
    } else {
        port
    };
    let key = "fold-pi-failure/s-1";
    chat.put_state(&[(key.into(), Some("answer:only copy".to_owned()))])
        .unwrap();
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: false,
    };
    let start = std::time::Instant::now();
    let result = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
    assert!(
        start.elapsed() < Duration::from_millis(2900),
        "the brain waited {:?} for a catalog",
        start.elapsed()
    );
    assert!(result.is_err());
    assert_eq!(
        chat.state(key).unwrap().as_deref(),
        Some("answer:only copy")
    );
    let sent = serde_json::to_string(&*requests.lock().unwrap()).unwrap();
    assert!(
        sent.contains("_acpmux/harnesses") && !sent.contains("_acpmux/kill"),
        "{sent}"
    );
    // The idle probes run again on every pass. Wait for the slow
    // daemon to answer before testing the next pass on the same link.
    std::thread::sleep(Duration::from_millis(4100));
    let result = turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
    assert!(result.is_ok(), "{result:?}");
    assert_eq!(
        chat.state(key).unwrap().as_deref(),
        Some("answer:only copy")
    );
    let calls = requests.lock().unwrap();
    for method in ["_acpmux/harnesses", "_acpmux/kill"] {
        assert_eq!(
            calls.iter().filter(|q| q["method"] == method).count(),
            1,
            "{method}: {calls:?}"
        );
    }
}

#[test]
fn a_pi_warning_late_refusal_after_session_loss_keeps_the_gate() {
    delayed_refusal(&["slow-catalog", "late-refusal", "guarded-close"]);
}

#[test]
fn a_pi_warning_late_refusal_after_journal_loss_keeps_the_gate() {
    delayed_refusal(&[
        "slow-catalog",
        "late-refusal",
        "guarded-close",
        "lost-history",
    ]);
}

fn delayed_refusal(scenario: &'static [&'static str]) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        scenario,
        Vec::new(),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let key = "fold-pi-failure/s-1";
    chat.put_state(&[(key.into(), Some("answer:unverified words".into()))])
        .unwrap();
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: false,
    };
    let adopt = || turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
    assert!(adopt().is_err());
    assert_eq!(
        chat.state(key).unwrap().as_deref(),
        Some("answer:unverified words")
    );
    std::thread::sleep(Duration::from_millis(900));
    let result = adopt();
    assert!(result.is_ok(), "{result:?}");
    let body = chat.state(key).unwrap().unwrap();
    assert!(
        body.starts_with("refused: ") && !body.contains("unverified words"),
        "{body}"
    );
    assert_eq!(
        requests
            .lock()
            .unwrap()
            .iter()
            .filter(|q| q["method"] == "_acpmux/harnesses")
            .count(),
        1
    );
}

#[test]
fn a_pi_result_cannot_ignore_a_change_that_precedes_a_missing_probe() {
    pending_on_wire(&["changed-before-missing", "guarded-close"]);
}

#[test]
fn a_pi_result_cannot_ignore_a_change_that_precedes_the_catalog_reply() {
    pending_on_wire(&["changed-during-lookup", "guarded-close"]);
}

#[test]
fn a_pi_result_rechecks_the_profile_through_a_missing_session_at_retirement() {
    pending_on_wire(&["changed-at-kill", "guarded-close"]);
}

#[test]
fn a_pi_result_rechecks_the_profile_through_a_successful_retirement() {
    pending_on_wire(&["changed-at-purge", "guarded-close"]);
}

#[test]
fn a_pi_result_keeps_the_profile_when_the_link_closes_after_acknowledging_purge() {
    pending_on_wire(&["changed-at-purge", "guarded-close", "drop-after-ack"]);
}

#[test]
fn a_pi_result_keeps_the_profile_when_the_purge_reply_is_lost() {
    pending_on_wire(&["changed-at-purge", "guarded-close", "drop-purge-reply"]);
}

fn pending_on_wire(scenario: &'static [&'static str]) {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with_history(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        scenario,
        Vec::new(),
    );
    let port = Acpmux::new(socket, None, Vec::new());
    // The link reader forwards watch changes, but the brain is busy
    // in adoption and cannot dispatch one until this call returns.
    connect(&port);
    let chat = common::open_chat(&dir.path().join("chat"));
    let key = "fold-pi-failure/s-1";
    chat.put_state(&[
        (key.into(), Some("answer:unverified words".into())),
        ("fold-pending-profile/s-1".into(), Some("claude".into())),
    ])
    .unwrap();
    let orphan = turn::Orphan {
        session: "s-1".into(),
        after: 0,
        owner_stopped: false,
    };
    let adopt = || turn::adopt_orphan(&*port, &chat, &orphan, &|_| {});
    if scenario.contains(&"drop-purge-reply") || scenario.contains(&"drop-after-ack") {
        let first = adopt();
        assert!(first.is_err());
        assert_eq!(
            chat.state("fold-pending-profile/s-1").unwrap().as_deref(),
            Some("unknown-harness"),
            "{first:?}"
        );
        let new_socket = dir.path().join("next.sock");
        serve_with_history(
            UnixListener::bind(&new_socket).unwrap(),
            requests.clone(),
            false,
            &["empty-replacement", "guarded-close"],
            Vec::new(),
        );
        let replacement = Acpmux::new(new_socket, None, Vec::new());
        connect(&replacement);
        turn::adopt_orphan(&*replacement, &chat, &orphan, &|_| {}).unwrap();
    } else if let Err(why) = adopt() {
        assert!(why.contains("waiting for an adoption page"), "{why}");
        assert_eq!(
            chat.state(key).unwrap().as_deref(),
            Some("answer:unverified words")
        );
        adopt().unwrap();
    }
    let body = chat.state(key).unwrap().unwrap();
    assert!(
        body.starts_with("refused: ") && !body.contains("unverified words"),
        "{body}"
    );
}
