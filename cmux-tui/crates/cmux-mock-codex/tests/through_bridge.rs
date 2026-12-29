//! The mock as acpmux sees it: through the real Codex-to-ACP translator, each kind of event a
//! Codex chat shows arrives as the ACP update a client draws.

use super::support;

use serde_json::Value;
use support::Rig;

fn scratch(name: &str) -> std::path::PathBuf {
    let dir =
        std::env::temp_dir().join(format!("cmux-mock-codex-test-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

fn kinds(updates: &[Value]) -> Vec<String> {
    updates.iter().filter_map(|u| u["sessionUpdate"].as_str().map(str::to_owned)).collect()
}

fn tool_kinds(updates: &[Value]) -> Vec<String> {
    updates
        .iter()
        .filter(|u| u["sessionUpdate"] == "tool_call")
        .filter_map(|u| u["kind"].as_str().map(str::to_owned))
        .collect()
}

#[test]
fn a_full_turn_streams_reasoning_text_and_every_tool_kind() {
    let mut rig = Rig::new(&scratch("full"));
    let sid = rig.new_session(1);
    let answer = rig.prompt(2, &sid, "mock:reasoning mock:exec mock:edit mock:web mock:plan", true);
    assert_eq!(answer["result"]["stopReason"], "end_turn", "{answer}");
    let ups = rig.updates(&sid);
    let k = kinds(&ups);
    for want in [
        "agent_thought_chunk",
        "agent_message_chunk",
        "tool_call",
        "tool_call_update",
        "plan",
        "usage_update",
    ] {
        assert!(k.iter().any(|x| x == want), "no {want} in {k:?}");
    }
    let tools = tool_kinds(&ups);
    for want in ["execute", "edit", "fetch", "read", "search"] {
        assert!(tools.iter().any(|x| x == want), "no {want} tool in {tools:?}");
    }
}

#[test]
fn an_edit_arrives_as_a_before_and_after_diff() {
    let mut rig = Rig::new(&scratch("diff"));
    let sid = rig.new_session(1);
    rig.prompt(2, &sid, "mock:edit", true);
    let diff = rig
        .updates(&sid)
        .into_iter()
        .flat_map(|u| u["content"].as_array().cloned().unwrap_or_default())
        .find(|c| c["type"] == "diff")
        .expect("a diff block");
    let (old, new) = (
        diff["oldText"].as_str().unwrap_or_default(),
        diff["newText"].as_str().unwrap_or_default(),
    );
    assert!(!old.is_empty() && old != new, "{diff}");
    assert!(
        new.contains("changed: keep the budget per host") && new.contains("added: cap the delay"),
        "{new}"
    );
}

#[test]
fn an_approval_is_asked_and_allowing_it_runs_the_command() {
    let mut rig = Rig::new(&scratch("allow"));
    let sid = rig.new_session(1);
    let answer = rig.prompt(2, &sid, "mock:approval", true);
    assert_eq!(answer["result"]["stopReason"], "end_turn", "{answer}");
    let asks = rig.client.iter().filter(|m| m["method"] == "session/request_permission").count();
    assert_eq!(asks, 1);
    let ran = rig.updates(&sid).iter().any(|u| {
        u["sessionUpdate"] == "tool_call_update"
            && u["status"] == "completed"
            && u["rawOutput"]["exit_code"] == 0
    });
    assert!(ran, "the approved command never completed");
}

#[test]
fn a_declined_approval_does_not_run_the_command() {
    let mut rig = Rig::new(&scratch("deny"));
    let sid = rig.new_session(1);
    rig.prompt(2, &sid, "mock:approval", false);
    let ups = rig.updates(&sid);
    assert!(
        ups.iter().any(|u| u["sessionUpdate"] == "tool_call_update" && u["status"] == "failed"),
        "no declined call"
    );
    assert!(!ups.iter().any(|u| u["rawOutput"]["exit_code"] == 0 && u["kind"] == "execute"));
}

#[test]
fn a_failed_turn_reaches_the_client_as_an_error() {
    let mut rig = Rig::new(&scratch("error"));
    let sid = rig.new_session(1);
    let answer = rig.prompt(2, &sid, "mock:error", true);
    let message = answer["error"]["message"].as_str().unwrap_or_default();
    // Worded as Codex words its failures: nothing in it says mock.
    assert!(!message.is_empty() && !message.to_lowercase().contains("mock"), "{answer}");
    // The failing command's output is in the transcript too.
    assert!(rig.updates(&sid).iter().any(|u| u["status"] == "failed"));
}

#[test]
fn a_long_turn_streams_a_long_answer() {
    let mut rig = Rig::new(&scratch("long"));
    let sid = rig.new_session(1);
    rig.prompt(2, &sid, "mock:long", true);
    let text: String = rig
        .updates(&sid)
        .iter()
        .filter(|u| u["sessionUpdate"] == "agent_message_chunk")
        .filter_map(|u| u["content"]["text"].as_str())
        .collect();
    assert!(text.contains("## Part 6"), "{text}");
}

#[test]
fn many_sessions_run_turns_at_once() {
    let mut rig = Rig::new(&scratch("many"));
    let sids: Vec<String> = (0..20).map(|i| rig.new_session(100 + i)).collect();
    for (i, sid) in sids.iter().enumerate() {
        let answer = rig.prompt(200 + i as i64, sid, "mock:quick", true);
        assert!(answer.get("result").is_some(), "{answer}");
    }
    for sid in &sids {
        assert!(
            kinds(&rig.updates(sid)).iter().any(|k| k == "agent_message_chunk"),
            "{sid} got no text"
        );
    }
}

#[test]
fn random_turns_always_end() {
    let mut rig = Rig::new(&scratch("random"));
    let sid = rig.new_session(1);
    for i in 0..25 {
        let prompt = cmux_mock_codex::content::PROMPTS[i % cmux_mock_codex::content::PROMPTS.len()];
        let answer = rig.prompt(10 + i as i64, &sid, prompt, i % 2 == 0);
        assert!(answer.get("result").is_some() || answer.get("error").is_some(), "{answer}");
    }
}
