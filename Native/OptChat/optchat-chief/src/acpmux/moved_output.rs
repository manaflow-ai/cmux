//! Output for a Claude command that a correction moved into the background.
//! The caller's path is only a check against two daemon records. Only the
//! process API can supply bytes and only for this session's current wake.

use super::{RpcClient, Value, json};
use base64::Engine;
use std::time::Duration;

const MAX_BYTES: usize = 12 * 1024;
const DEADLINE: Duration = Duration::from_secs(1);
const WINDOW: u64 = 64;

pub(super) fn fetch(client: &RpcClient, session: &str, start: u64, path: &str) -> Option<String> {
    if session.is_empty() || session.contains('/') || start == 0 || path.is_empty() {
        return None;
    }
    let after = start.saturating_sub(WINDOW);
    let result = client
        .request_within(
            "_acpmux/events",
            json!({"sessionId":session, "afterSeq":after,"limit":2 * WINDOW}),
            DEADLINE,
        )
        .ok()?;
    let events = result.get("events")?.as_array()?;
    if result
        .get("hasMore")
        .and_then(Value::as_bool)
        .unwrap_or(false)
        || events.len() >= (2 * WINDOW) as usize
    {
        return None;
    }
    let id = completed_process(events, session, start, path)?;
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
    let mut process: Option<&str> = None;
    let mut cause = None;
    for event in events {
        let seq = event.get("seq")?.as_u64()?;
        if seq <= last || event.get("sessionId").is_some_and(|sid| sid != session) {
            return None;
        }
        last = seq;
        let msg = event.get("msg")?;
        match (event.get("dir")?.as_str()?, event.get("kind")?.as_str()?) {
            ("in", "claude.system.task_notification") if msg["output_file"] == path => {
                if notice.is_some() || seq >= start || msg["status"] != "completed" {
                    return None;
                }
                let task = msg["task_id"].as_str()?;
                let tool = msg["tool_use_id"].as_str()?;
                if task.is_empty() || task.contains('/') || tool.is_empty() {
                    return None;
                }
                notice = Some((task, tool));
            }
            ("mux", "process_update") => {
                let p = msg.get("process")?;
                if p["outputFile"] != path {
                    if process.is_some_and(|id| p["id"] == id) {
                        return None;
                    }
                    continue;
                }
                // The earlier running event can name the same path.
                if notice.is_none() && p["state"] == "running" {
                    continue;
                }
                let (task, tool) = notice?;
                if process.is_some()
                    || seq >= start
                    || p["sessionId"] != session
                    || p["harness"] != "claude"
                    || p["origin"] != "user_backgrounded"
                    || p["state"] != "exited"
                    || p["exitCode"] != 0
                    || !p["subagentSessionId"].is_null()
                    || p["taskId"] != task
                    || p["toolCallId"] != tool
                    || p["id"] != format!("{session}/{task}")
                {
                    return None;
                }
                process = Some(p["id"].as_str()?);
            }
            ("mux", "background_turn") if seq >= start => {
                if seq != start
                    || process.is_none()
                    || msg["state"] != "started"
                    || msg["trigger"] != "task_notification"
                    || msg["cause"]["kind"] != "shell"
                    || msg["cause"]["status"] != "completed"
                    || msg["cause"]["origin"] != notice?.1
                {
                    return None;
                }
                cause = process;
            }
            ("mux", "turn_started" | "turn_end" | "turn_error") if seq >= start => return None,
            _ => {}
        }
    }
    cause.map(str::to_owned)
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
        let (a, b) = UnixStream::pair().unwrap();
        let client = RpcClient::over(a, |_| {}).unwrap();
        let worker = std::thread::spawn(move || {
            b.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
            let mut reader = BufReader::new(b);
            for (method, params, result) in [
                (
                    "_acpmux/events",
                    json!({"sessionId":"here","afterSeq":124,"limit":128}),
                    json!({"events":events(),"hasMore":false}),
                ),
                (
                    "_acpmux/process/tail",
                    json!({"processId":"here/job","maxBytes":MAX_BYTES}),
                    contents(),
                ),
            ] {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let req: Value = serde_json::from_str(&line).unwrap();
                assert_eq!(req["method"], method);
                assert_eq!(req["params"], params);
                writeln!(
                    reader.get_mut(),
                    "{}",
                    json!({"jsonrpc":"2.0","id":req["id"],"result":result})
                )
                .unwrap();
            }
        });
        let result = fetch(&client, "here", 188, FILE);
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
