//! A Pi shell's result travels as terminal deltas. A follow-up after
//! interruption starts a new session and has only the folded conversation.

use std::time::Instant;

use cmux_chief::acp::AcpmuxEvent;
use optchat_chief::fold::{Entry, TurnFold};
use optchat_core::Kind;
use serde_json::{json, value::Value};

fn send(fold: &mut TurnFold, seq: u64, id: &str, mut body: Value) -> Vec<Entry> {
    let kind = if body.get("title").is_some() {
        "tool_call"
    } else {
        "tool_call_update"
    };
    body["sessionUpdate"] = json!(kind);
    body["toolCallId"] = json!(id);
    let event: AcpmuxEvent = serde_json::from_value(json!({
        "seq": seq, "at": 1_792_400_000_000_u64 + seq, "dir": "in", "kind": kind,
        "msg": {"method": "session/update", "params": {"sessionId": "pi", "update": body}}
    }))
    .unwrap();
    fold.apply(&event)
}

fn begin(fold: &mut TurnFold, seq: u64, id: &str) {
    let entries = send(
        fold,
        seq,
        id,
        json!({"title":"uuidgen", "kind":"execute", "status":"in_progress",
               "rawInput":{"command":"uuidgen"}, "content":[{"type":"terminal","terminalId":id}],
               "_meta":{"terminal_info":{"terminal_id":id,"cwd":"/tmp"}}}),
    );
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].kind, Kind::Tool);
}

fn chunk(fold: &mut TurnFold, seq: u64, id: &str, text: &str) {
    let entries = send(
        fold,
        seq,
        id,
        json!({"status":"in_progress","_meta":{"terminal_output":{"terminal_id":id,"data":text}}}),
    );
    assert!(entries.is_empty());
}

fn finish(id: &str, code: i32) -> Value {
    json!({"status":if code == 0 { "completed" } else { "failed" },
           "rawOutput":{"exit_code":code},
           "_meta":{"terminal_exit":{"terminal_id":id,"exit_code":code,"signal":null}}})
}

fn echo(entries: &[Entry]) -> &str {
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].kind, Kind::Echo);
    &entries[0].text
}

#[test]
fn pi_terminal_deltas_survive_the_exit_only_update_and_replay_once() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "bash");
    chunk(&mut fold, 2, "bash", "PINE-START\n");
    chunk(&mut fold, 2, "bash", "PINE-START\n");
    chunk(
        &mut fold,
        3,
        "bash",
        "6E162ADA-761E-44CD-8C2A-BF104D365EF0\n",
    );
    let entries = send(&mut fold, 4, "bash", finish("bash", 0));
    let output = echo(&entries);
    assert!(
        output.starts_with("PINE-START\n6E162ADA-761E-44CD-8C2A-BF104D365EF0\n"),
        "{output}"
    );
    assert_eq!(output.matches("PINE-START").count(), 1);
    assert!(send(&mut fold, 4, "bash", finish("bash", 0)).is_empty());
    assert!(send(&mut fold, 5, "bash", finish("bash", 0)).is_empty());
    let steps = fold.take_run_steps(Instant::now(), true);
    let tool = &steps.iter().find(|s| s["kind"] == "tool").unwrap()["tool"];
    assert_eq!(tool["exit_code"], 0);
    assert_eq!(
        tool["output"],
        "PINE-START\n6E162ADA-761E-44CD-8C2A-BF104D365EF0\n"
    );
    let traces = fold.take_tool_traces();
    assert_eq!(traces.len(), 1);
    assert_eq!(traces[0].result_bytes, output.len());
}

#[test]
fn interleaved_terminals_keep_the_last_chunk_and_failure_separate() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "a");
    begin(&mut fold, 2, "b");
    chunk(&mut fold, 3, "a", "first ");
    chunk(&mut fold, 4, "b", "bad path");
    let mut end = finish("a", 0);
    end["_meta"]["terminal_output"] = json!({"terminal_id":"a","data":"result"});
    let a = send(&mut fold, 5, "a", end);
    let b = send(&mut fold, 6, "b", finish("b", 7));
    assert_eq!(echo(&a), "first result");
    assert!(!echo(&a).contains("bad path"));
    assert!(echo(&b).starts_with("error: bad path"));
    assert!(echo(&b).contains('7'));
    assert!(!echo(&b).contains("first"));
    let steps = fold.take_run_steps(Instant::now(), true);
    let outputs: Vec<_> = steps.iter().map(|s| &s["tool"]["output"]).collect();
    assert!(outputs.contains(&&json!("first result")), "{steps:?}");
    assert!(outputs.contains(&&json!("bad path")), "{steps:?}");
}

#[test]
fn final_text_or_structured_results_stay_authoritative() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "a");
    chunk(&mut fold, 2, "a", "progress");
    let mut end = finish("a", 0);
    end["content"] = json!([{"type":"content","content":{"type":"text","text":"complete"}}]);
    assert_eq!(echo(&send(&mut fold, 3, "a", end)), "complete");
    begin(&mut fold, 4, "b");
    chunk(&mut fold, 5, "b", "progress");
    let mut end = finish("b", 0);
    end["rawOutput"]["stdout"] = json!("done");
    let result = send(&mut fold, 6, "b", end);
    let value: Value = serde_json::from_str(echo(&result)).unwrap();
    assert_eq!(value["stdout"], "done");
}

#[test]
fn unrelated_terminals_and_codex_snapshot_deltas_do_not_become_results() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "a");
    send(
        &mut fold,
        2,
        "a",
        json!({"status":"in_progress","_meta":{
            "terminal_output":{"terminal_id":"b","data":"other"},
            "terminal_output_delta":{"data":"snapshot increment"}
        }}),
    );
    let result = send(&mut fold, 3, "a", finish("a", 0));
    assert_eq!(echo(&result), r#"{"exit_code":0}"#);
}

#[test]
fn a_sole_terminal_chunk_on_completion_needs_no_raw_output() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "a");
    let result = send(
        &mut fold,
        2,
        "a",
        json!({"status":"completed","_meta":{"terminal_output":{"terminal_id":"a","data":"ok"}}}),
    );
    assert_eq!(echo(&result), "ok");
}

#[test]
fn long_terminal_output_keeps_both_ends_within_the_memory_budget() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "a");
    chunk(&mut fold, 2, "a", "start");
    chunk(&mut fold, 3, "a", &"山".repeat(optchat_core::CAP * 5));
    chunk(&mut fold, 4, "a", "end ✓");
    let result = send(&mut fold, 5, "a", finish("a", 0));
    let text = echo(&result);
    assert!(text.starts_with("start") && text.contains("end ✓"));
    assert!(text.chars().count() <= optchat_core::CAP);
    assert!(text.contains("..."));
}

#[test]
fn failed_stream_fits_the_budget_with_a_single_marker_and_reports_truncation() {
    let mut fold = TurnFold::new();
    begin(&mut fold, 1, "a");
    chunk(&mut fold, 2, "a", "start");
    chunk(&mut fold, 3, "a", &"x".repeat(optchat_core::CAP * 2));
    chunk(&mut fold, 4, "a", "end");
    let result = send(&mut fold, 5, "a", finish("a", 9));
    let text = echo(&result);
    assert!(text.starts_with("error: start") && text.contains("end"));
    assert!(text.contains('9'));
    assert_eq!(text.matches("[...]").count(), 1);
    assert!(text.chars().count() <= optchat_core::CAP);
    let steps = fold.take_run_steps(Instant::now(), true);
    let tool = &steps.iter().find(|s| s["kind"] == "tool").unwrap()["tool"];
    assert_eq!(tool["output_truncated"], true);
    assert_eq!(tool["exit_code"], 9);
    assert!(tool["output"].as_str().unwrap().ends_with("end"));
}

#[test]
fn an_explicit_terminal_binding_and_camel_case_exit_are_honored() {
    for declaration in [
        json!({"content":[{"type":"terminal","terminalId":"t1"}]}),
        json!({"_meta":{"terminal_info":{"terminal_id":"t1"}}}),
    ] {
        let mut fold = TurnFold::new();
        let mut start = declaration;
        start["title"] = json!("Bash");
        start["rawInput"] = json!({"command":"echo hi"});
        send(&mut fold, 1, "sh", start);
        chunk(&mut fold, 2, "sh", "unrelated");
        send(
            &mut fold,
            3,
            "sh",
            json!({"status":"in_progress","_meta":{"terminal_output":{"terminal_id":"t1","data":"bound"}}}),
        );
        let result = send(
            &mut fold,
            4,
            "sh",
            json!({"status":"failed","rawOutput":{"exitCode":7}}),
        );
        assert_eq!(echo(&result), "error: bound\n[exit code 7]");
    }
}
