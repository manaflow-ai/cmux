//! Output for a Claude command that a correction moved into the background.
//! The caller's path is only a check against two daemon records. Only the
//! process API can supply bytes and only for this session's current wake.

use super::{RpcClient, Value};
use base64::Engine;
use serde_json::json;
use std::time::Duration;

const MAX_BYTES: usize = 12 * 1024;
const DEADLINE: Duration = Duration::from_secs(1);
const WINDOW: u64 = 4096;
const KINDS: [&str; 6] = [
    "claude.system.task_notification",
    "process_update",
    "background_turn",
    "turn_started",
    "turn_end",
    "turn_error",
];

pub(super) fn fetch(client: &RpcClient, session: &str, start: u64, path: &str) -> Option<String> {
    if session.is_empty() || session.contains('/') || start == 0 || path.is_empty() {
        return None;
    }
    // Only lifecycle records matter. Hundreds of streamed deltas or a
    // large tool response cannot crowd the notification off this page.
    let until = std::time::Instant::now() + DEADLINE;
    let after = start.saturating_sub(WINDOW);
    // Start at the newest matching lifecycle record. Earlier turns can
    // fill many pages before even a very small, recent notification.
    let mut before = 9_007_199_254_740_991u64;
    let mut events = Vec::new();
    let id = loop {
        let mut result = client
            .request_within(
                "_acpmux/events",
                json!({"sessionId":session,"afterSeq":after,"beforeSeq":before,"limit":128,"kinds":KINDS}),
                until.checked_duration_since(std::time::Instant::now())?,
            )
            .ok()?;
        let more = result.get("hasMore").map_or(Some(false), Value::as_bool)?;
        let rows = result.get_mut("events")?.as_array_mut()?;
        let oldest = rows.first()?.get("seq")?.as_u64()?;
        if rows.len() > 128 || oldest <= after || rows.last()?.get("seq")?.as_u64()? >= before {
            return None;
        }
        before = oldest;
        let boundary = rows.iter().rposition(|e| {
            e["dir"] == "mux"
                && e["seq"].as_u64().is_some_and(|s| s < start)
                && match e["kind"].as_str() {
                    Some("background_turn") => e["msg"]["state"] == "started",
                    Some("turn_started" | "turn_end" | "turn_error") => true,
                    _ => false,
                }
        });
        let mut page = rows.split_off(boundary.unwrap_or(0));
        if events.len() + page.len() > 512 {
            return None;
        }
        page.append(&mut events);
        events = page;
        if !more || boundary.is_some() {
            break completed_process(&events, session, start, path)?;
        }
    };
    let tail = client
        .request_within(
            "_acpmux/process/tail",
            json!({"processId":id,"maxBytes":MAX_BYTES}),
            DEADLINE,
        )
        .ok()?;
    decode(&tail)
}

fn completed_process(events: &[Value], session: &str, start: u64, path: &str) -> Option<String> {
    let mut last = 0;
    let mut notice = None;
    let mut process: Option<(&str, &str)> = None;
    let mut cause = None;
    let mut others = Vec::new();
    let mut prior = None;
    for event in events {
        let seq = event.get("seq")?.as_u64()?;
        if seq <= last || event.get("sessionId").is_some_and(|sid| sid != session) {
            return None;
        }
        last = seq;
        let msg = event.get("msg")?;
        match (event.get("dir")?.as_str()?, event.get("kind")?.as_str()?) {
            ("in", "claude.system.task_notification") => {
                let interim = msg["interim"] == true
                    || msg["summary"].as_str().is_some_and(|s| {
                        s.contains("waiting on its own background work")
                            || s.contains("may be interim")
                    });
                if msg["output_file"] != path {
                    if seq < start
                        && (msg["status"] == "failed" || (msg["status"] == "completed" && !interim))
                    {
                        others.push(msg);
                    }
                    continue;
                }
                if notice.is_some() || seq >= start || msg["status"] != "completed" || interim {
                    return None;
                }
                let task = msg["task_id"].as_str()?;
                let tool = msg["tool_use_id"].as_str();
                if task.is_empty()
                    || task.contains('/')
                    || tool == Some("")
                    || (tool.is_none() && !msg["tool_use_id"].is_null())
                {
                    return None;
                }
                notice = Some((task, tool));
            }
            ("mux", "process_update") => {
                let p = msg.get("process")?;
                if p["outputFile"] != path {
                    if process.is_some_and(|(id, _)| p["id"] == id) {
                        return None;
                    }
                    continue;
                }
                if notice.is_none() && p["state"] == "running" {
                    continue;
                }
                let (task, tool) = notice?;
                let call = p["toolCallId"].as_str().filter(|id| !id.is_empty())?;
                if process.is_some()
                    || seq >= start
                    || p["sessionId"] != session
                    || p["harness"] != "claude"
                    || !crate::fold::follows_process(p)
                    || p["state"] != "exited"
                    || (!p["exitCode"].is_null() && p["exitCode"] != 0)
                    || !p["subagentSessionId"].is_null()
                    || p["taskId"] != task
                    || tool.is_some_and(|t| call != t)
                    || p["id"] != format!("{session}/{task}")
                {
                    return None;
                }
                process = Some((p["id"].as_str()?, call));
            }
            ("mux", "background_turn" | "turn_started" | "turn_end" | "turn_error")
                if seq < start =>
            {
                // The daemon takes pending causes at start, not end. A
                // notification received inside the previous bracket can
                // therefore belong to this one. Require a matched end.
                if event["kind"] == "background_turn" {
                    match msg["state"].as_str() {
                        Some("started") if prior.is_none() => {
                            prior = Some(msg["id"].as_str().filter(|s| !s.is_empty())?)
                        }
                        // A long previous bracket can begin before the
                        // window. Keep later completions, but never carry
                        // evidence across an end whose start we lack.
                        Some("ended") if prior.is_none() && notice.is_none() => {
                            others.clear();
                            continue;
                        }
                        Some("ended") if prior.take().is_some_and(|id| msg["id"] == id) => continue,
                        _ => return None,
                    }
                }
                // Never use a result already due to an earlier report.
                if notice.is_some() {
                    return None;
                }
                others.clear();
            }
            ("mux", "background_turn") if seq == start => {
                if prior.is_some()
                    || msg["state"] != "started"
                    || msg["trigger"] != "task_notification"
                {
                    return None;
                }
                cause = Some(msg.get("cause")?);
            }
            ("mux", "background_turn" | "turn_started" | "turn_end" | "turn_error") => return None,
            _ => {}
        }
    }
    let (task, tool) = notice?;
    let (id, call) = process?;
    let cause = cause?;
    // A wake groups several notifications and names only its heaviest
    // cause. Verify the named source belongs to that same group.
    if !matches!(
        cause["kind"].as_str(),
        Some("shell" | "monitor" | "subagent_step" | "subagent" | "unknown")
    ) {
        return None;
    }
    if others
        .iter()
        .any(|n| n["task_id"] == task || n["tool_use_id"] == call)
    {
        return None;
    }
    // A task-only notice has no tool_use_id to put into the cause.
    // Match the wake to the final batch, independently of the exact
    // task/process pair above. The cause never selects an output file.
    let origin = match &cause["origin"] {
        Value::Null => None,
        Value::String(s) if !s.is_empty() => Some(s.as_str()),
        _ => return None,
    };
    let own = (origin == Some(call) || (origin.is_none() && tool.is_none()))
        && cause["status"] == "completed"
        && matches!(cause["kind"].as_str(), Some("shell" | "unknown"));
    let named_peer = others.iter().any(|n| {
        n["task_id"]
            .as_str()
            .is_some_and(|id| !id.is_empty() && !id.contains('/'))
            && n["status"] == cause["status"]
            && match origin {
                Some(s) => n["tool_use_id"] == s,
                None => n["tool_use_id"].is_null(),
            }
    });
    if !own && !named_peer {
        return None;
    }
    Some(id.to_owned())
}

fn decode(tail: &Value) -> Option<String> {
    if tail["eof"] != true {
        return None;
    }
    let encoded = tail["data"].as_str()?;
    if encoded.is_empty() || encoded.len() > MAX_BYTES * 4 / 3 {
        return None;
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(encoded)
        .ok()?;
    let from = tail["fromByte"].as_u64()?;
    if bytes.contains(&0) || from.checked_add(bytes.len() as u64)? != tail["nextByte"].as_u64()? {
        return None;
    }
    if from == 0 {
        String::from_utf8(bytes).ok()
    } else {
        Some(format!(
            "[last {} bytes, earlier output omitted]\n{}",
            bytes.len(),
            String::from_utf8_lossy(&bytes)
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::os::unix::net::UnixStream;
    const FILE: &str = "/never/open/this.output";

    fn events() -> Vec<Value> {
        vec![
            json!({"dir":"in","kind":"claude.system.task_notification","seq":178,"msg":{
                "status":"completed","task_id":"job","tool_use_id":"tool","output_file":FILE}}),
            json!({"dir":"mux","kind":"process_update","seq":180,"msg":{"process":{
                "id":"here/job","taskId":"job","sessionId":"here","toolCallId":"tool",
                "state":"exited","exitCode":0,"outputFile":FILE,"harness":"claude",
                "origin":"user_backgrounded","subagentSessionId":null}}}),
            json!({"dir":"mux","kind":"background_turn","seq":188,"msg":{
                "trigger":"task_notification","state":"started",
                "cause":{"origin":"tool","kind":"shell","status":"completed"}}}),
        ]
    }
    fn contents() -> Value {
        json!({"data":base64::engine::general_purpose::STANDARD.encode("two\n"),
            "fromByte":0,"nextByte":4,"eof":true})
    }

    #[test]
    fn a_completed_background_command_uses_only_the_process_id_on_the_wire() {
        wire(events());
    }

    #[test]
    fn a_claude_background_shell_can_only_read_its_own_completed_output() {
        for origin in ["background", "auto_backgrounded"] {
            let mut log = events();
            log[1]["msg"]["process"]["origin"] = json!(origin);
            wire(log);
        }
    }

    #[test]
    fn one_background_wake_can_collect_several_final_shells() {
        for kind in ["shell", "monitor", "subagent_step"] {
            let mut batch = events();
            let mut start = batch.pop().unwrap();
            let status = if kind == "shell" {
                "completed"
            } else {
                "failed"
            };
            batch.push(json!({"seq":182,"dir":"in","kind":"claude.system.task_notification","msg":{"tool_use_id":"other","task_id":"other","output_file":"/other","status":status}}));
            start["msg"]["cause"] = json!({"origin":"other","kind":kind,"status":status});
            batch.push(start);
            wire(batch);
        }
    }

    #[test]
    fn a_unique_task_only_completion_can_omit_an_exit_code() {
        let mut e = events();
        e[0]["msg"].as_object_mut().unwrap().remove("tool_use_id");
        e[1]["msg"]["process"]["exitCode"] = Value::Null;
        e[2]["msg"]["cause"]
            .as_object_mut()
            .unwrap()
            .remove("origin");
        wire(e);
    }

    #[test]
    fn unrelated_deltas_cannot_fill_the_page_before_read() {
        let mut history = events();
        for seq in 189..500 {
            history.push(json!({"dir":"in","seq":seq,"kind":"agent_thought_chunk","msg":{}}));
        }
        wire(history);
    }

    #[test]
    fn a_completed_task_from_an_earlier_bracket_cannot_be_reused() {
        for kind in ["background_turn", "turn_started", "turn_end", "turn_error"] {
            let mut e = events();
            e.insert(
                2,
                json!({"seq":183,"dir":"mux","kind":kind,"msg":{"state":"ended"}}),
            );
            assert!(completed_process(&e, "here", 188, FILE).is_none(), "{kind}");
        }
    }

    #[test]
    fn a_task_only_cause_can_name_a_group_with_identifiable_commands() {
        for omit_first in [false, true] {
            let mut e = events();
            let mut start = e.pop().unwrap();
            start["msg"]["cause"]
                .as_object_mut()
                .unwrap()
                .remove("origin");
            if omit_first {
                e[0]["msg"].as_object_mut().unwrap().remove("tool_use_id");
            }
            let mut other = e[0].clone();
            other["seq"] = json!(181);
            other["msg"]["task_id"] = json!("job2");
            other["msg"].as_object_mut().unwrap().remove("tool_use_id");
            other["msg"]["output_file"] = json!("/other");
            let mut second = e[1].clone();
            second["seq"] = json!(182);
            second["msg"]["process"]["id"] = json!("here/job2");
            second["msg"]["process"]["taskId"] = json!("job2");
            second["msg"]["process"]["toolCallId"] = json!("tool2");
            second["msg"]["process"]["outputFile"] = json!("/other");
            e.extend([other, second, start]);
            assert_eq!(
                completed_process(&e, "here", 188, FILE).as_deref(),
                Some("here/job")
            );
            assert_eq!(
                completed_process(&e, "here", 188, "/other").as_deref(),
                Some("here/job2")
            );
            e[2]["msg"]["task_id"] = json!("job");
            assert!(completed_process(&e, "here", 188, FILE).is_none());
        }
    }

    #[test]
    fn a_notification_during_a_report_is_pending_until_the_next_start() {
        let mut e = events();
        e.insert(
            0,
            json!({"seq":170,"dir":"mux","kind":"background_turn","msg":{
            "id":"bg-160","state":"started","trigger":"task_notification"}}),
        );
        e.insert(
            3,
            json!({"seq":182,"dir":"mux","kind":"background_turn","msg":{
            "id":"bg-160","state":"ended","trigger":"task_notification"}}),
        );
        e.insert(4,json!({"seq":185,"dir":"in","kind":"claude.system.task_notification",
            "msg":{"task_id":"other","tool_use_id":"low","status":"completed","output_file":"/other"}}));
        assert_eq!(
            completed_process(&e, "here", 188, FILE).as_deref(),
            Some("here/job")
        );
        e[3]["msg"]["id"] = json!("stale");
        assert!(completed_process(&e, "here", 188, FILE).is_none());
    }

    #[test]
    fn a_summary_still_waiting_is_never_a_final_shell_result() {
        for text in [
            "The agent is waiting on its own background work.",
            "Its result may be interim.",
        ] {
            let mut e = events();
            e[0]["msg"]["summary"] = json!(text);
            assert!(completed_process(&e, "here", 188, FILE).is_none());
            e[0]["msg"]["summary"] = json!("Completed");
            e[0]["msg"]["interim"] = json!(true);
            assert!(completed_process(&e, "here", 188, FILE).is_none());
        }
    }

    #[test]
    fn old_turns_do_not_consume_the_page_budget_for_the_active_report() {
        let mut history = (1..=520)
            .map(|seq| json!({"seq":seq,"dir":"mux","kind":"turn_end","msg":{}}))
            .collect::<Vec<_>>();
        let mut batch = events();
        for event in &mut batch {
            event["seq"] = json!(event["seq"].as_u64().unwrap() + 520);
        }
        history.extend(batch);
        wire(history);
    }

    #[test]
    fn a_long_previous_report_cannot_hide_a_later_completed_process() {
        let mut history = vec![
            json!({"seq":800,"dir":"mux","kind":"background_turn","msg":{"id":"prior","state":"started"}}),
            json!({"seq":4970,"dir":"mux","kind":"background_turn","msg":{"id":"prior","state":"ended"}}),
        ];
        let mut batch = events();
        for event in &mut batch {
            event["seq"] = json!(event["seq"].as_u64().unwrap() + 4812);
        }
        history.extend(batch);
        wire(history);
    }

    fn wire(history: Vec<Value>) {
        let start = history
            .iter()
            .rfind(|e| e["kind"] == "background_turn" && e["msg"]["state"] == "started")
            .unwrap()["seq"]
            .as_u64()
            .unwrap();
        let (a, b) = UnixStream::pair().unwrap();
        let client = RpcClient::over(a, |_| {}).unwrap();
        let worker = std::thread::spawn(move || {
            b.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
            let mut reader = BufReader::new(b);
            let mut after = start.saturating_sub(WINDOW);
            let mut before = 9007199254740991u64;
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line.is_empty() {
                    return;
                }
                let req: Value = serde_json::from_str(&line).unwrap();
                let p = &req["params"];
                if req["method"] == "_acpmux/process/tail" {
                    assert_eq!(*p, json!({"processId":"here/job","maxBytes":MAX_BYTES}));
                    writeln!(
                        reader.get_mut(),
                        "{}",
                        json!({"jsonrpc":"2.0","id":req["id"],"result":contents()})
                    )
                    .unwrap();
                    return;
                }
                assert_eq!(req["method"], "_acpmux/events");
                let backwards = p["beforeSeq"].is_u64();
                if backwards {
                    assert_eq!(p["beforeSeq"], before);
                }
                assert_eq!(p["sessionId"], "here");
                assert_eq!(p["kinds"], json!(KINDS));
                assert_eq!(p["afterSeq"], after);
                let selected = history
                    .iter()
                    .filter(|e| {
                        p["kinds"].as_array().unwrap().contains(&e["kind"])
                            && e["seq"].as_u64().unwrap() > after
                            && e["seq"].as_u64().unwrap() < before
                    })
                    .collect::<Vec<_>>();
                // Simulate a daemon page split by its byte budget.
                let more = selected.len() > 2;
                let count = selected.len().saturating_sub(2);
                let events = selected
                    .into_iter()
                    .skip(if backwards { count } else { 0 })
                    .take(2)
                    .collect::<Vec<_>>();
                if backwards {
                    before = events.first().unwrap()["seq"].as_u64().unwrap();
                } else {
                    after = events.last().unwrap()["seq"].as_u64().unwrap();
                }
                writeln!(reader.get_mut(),"{}",json!({"jsonrpc":"2.0","id":req["id"],"result":{"events":events,"hasMore":more}})).unwrap();
            }
        });
        let result = fetch(&client, "here", start, FILE);
        worker.join().unwrap();
        assert_eq!(result.as_deref(), Some("two\n"));
    }

    #[test]
    fn mismatched_ambiguous_and_expired_processes_supply_nothing() {
        for (idx, field, replacement) in [
            (0, "/dir", json!("out")),
            (0, "/msg/task_id", json!("other")),
            (0, "/msg/tool_use_id", json!("other")),
            (0, "/msg/status", json!("failed")),
            (0, "/msg/output_file", json!("/other")),
            (1, "/msg/process/id", json!("other/job")),
            (1, "/msg/process/sessionId", json!("other")),
            (1, "/msg/process/subagentSessionId", json!("peer")),
            (1, "/msg/process/toolCallId", json!("wrong")),
            (1, "/msg/process/outputFile", json!("/other")),
            (1, "/msg/process/state", json!("running")),
            (1, "/msg/process/exitCode", json!(11)),
            (1, "/msg/process/origin", json!("daemon")),
            (2, "/msg/cause/origin", json!("wrong")),
            (2, "/msg/cause/kind", json!("agent")),
            (2, "/msg/state", json!("ended")),
            (2, "/seq", json!(189)),
        ] {
            let mut e = events();
            *e[idx].pointer_mut(field).unwrap() = replacement;
            assert!(
                completed_process(&e, "here", 188, FILE).is_none(),
                "{field}"
            );
        }
        for idx in 0..3 {
            let mut e = events();
            let mut extra = e[idx].clone();
            extra["seq"] = json!(190);
            e.push(extra);
            assert!(completed_process(&e, "here", 188, FILE).is_none());
        }
        let e = events();
        assert!(completed_process(&e, "here", 188, "/other").is_none());
        assert!(completed_process(&e, "peer", 188, FILE).is_none());
    }

    #[test]
    fn incomplete_or_invalid_tails_are_rejected_and_truncation_is_explicit() {
        for (key, value) in [
            ("data", json!("?")),
            ("data", json!("")),
            ("eof", json!(false)),
            ("fromByte", json!(u64::MAX)),
            ("nextByte", json!(9)),
            ("data", json!("XAAAQQ==")),
            ("data", json!("a".repeat(MAX_BYTES * 2))),
        ] {
            let mut tail = contents();
            tail[key] = value;
            assert!(decode(&tail).is_none(), "{key}");
        }
        let mut tail = contents();
        tail["fromByte"] = json!(2);
        tail["nextByte"] = json!(6);
        assert_eq!(
            decode(&tail).as_deref(),
            Some("[last 4 bytes, earlier output omitted]\ntwo\n")
        );
    }
}
