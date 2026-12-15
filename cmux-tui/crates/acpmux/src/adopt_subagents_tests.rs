use super::fixture::background_session;
use super::*;
use std::path::PathBuf;

fn dir(name: &str) -> PathBuf {
    let dir =
        std::env::temp_dir().join(format!("acpmux-adopt-subagents-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn agent_call(id: &str, input: Value) -> PastTool {
    let mut call = crate::claude_stdio::tool_call_fields("Agent", &input);
    call.as_object_mut().unwrap().remove("content");
    PastTool {
        id: id.into(),
        call,
        done: json!({"status": "failed"}),
        started_at: Some(1),
        ended_at: None,
        proposed: None,
    }
}

fn settled(mut tool: PastTool, status: &str, text: &str) -> PastTool {
    tool.done = json!({"status": status,
        "content": [{"type": "content", "content": {"type": "text", "text": text}}]});
    tool.ended_at = Some(2);
    tool
}

#[test]
fn subagent_files_are_found_by_their_agent_call() {
    let dir = dir("files");
    let file = background_session(&dir, [true, false, true]);
    // Noise a folder holds: a transcript, a workflow folder, a bad name, a broken meta.
    std::fs::create_dir_all(dir.join("s1/subagents/workflows/wf_1")).unwrap();
    std::fs::write(dir.join("s1/subagents/agent-../x.meta.json"), "{}").ok();
    std::fs::write(dir.join("s1/subagents/agent-broken.meta.json"), "{not json").unwrap();
    let files = AgentFiles::beside(&file);
    let first = files.get("toolu_01SAREPRO0001").unwrap();
    assert_eq!(first.agent_id, format!("a{:016x}", 0xa11ce001u64));
    assert_eq!(first.finished, Some(true));
    assert_eq!(first.agent_type.as_deref(), Some("general-purpose"));
    assert_eq!(files.get("toolu_01SAREPRO0002").unwrap().finished, Some(false));
    assert!(files.get("toolu_unknown").is_none());
    assert!(AgentFiles::beside(&dir.join("none.jsonl")).is_empty());
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn a_finished_background_agent_spawns_and_ends_with_the_id_its_transcript_is_read_by() {
    let tool = settled(
        agent_call(
            "toolu_bg",
            json!({"description": "Check part 1", "subagent_type": "Explore",
            "prompt": "Check part 1.", "run_in_background": true}),
        ),
        "completed",
        "Async agent launched successfully.",
    );
    let files = AgentFiles::of([(
        "toolu_bg".to_owned(),
        AgentFile { agent_id: "a1".into(), finished: Some(true), ..Default::default() },
    )]);
    let (spawned, after) = records(&tool, "chat", &files).unwrap();
    assert_eq!(spawned["sessionUpdate"], "subagent_spawned");
    assert_eq!(spawned["subagentSessionId"], "chat/toolu_bg");
    assert_eq!(spawned["task"], "Check part 1");
    assert_eq!(spawned["prompt"], "Check part 1.");
    assert_eq!(spawned["background"], true);
    assert_eq!(spawned["_meta"]["claude"]["toolUseId"], "toolu_bg");
    assert_eq!(spawned["_meta"]["claude"]["subagentType"], "Explore");
    let after = after.unwrap();
    assert_eq!(after["sessionUpdate"], "subagent_state_update");
    assert_eq!(after["subagentSessionId"], "chat/toolu_bg");
    assert_eq!(after["state"], "completed");
    assert_eq!(after["agentId"], "a1");
}

#[test]
fn a_background_agent_not_finished_stays_running_with_its_agent_id() {
    let tool = settled(
        agent_call("toolu_bg", json!({"description": "d", "run_in_background": true})),
        "completed",
        "Async agent launched successfully.",
    );
    let files = AgentFiles::of([(
        "toolu_bg".to_owned(),
        AgentFile { agent_id: "a2".into(), finished: Some(false), ..Default::default() },
    )]);
    let (_, after) = records(&tool, "chat", &files).unwrap();
    let after = after.unwrap();
    assert_eq!(after["sessionUpdate"], "subagent_progress");
    assert_eq!(after["agentId"], "a2");
    assert_eq!(after["background"], true);
    // With no file it says nothing more: it may run on.
    assert!(records(&tool, "chat", &AgentFiles::default()).unwrap().1.is_none());
}

#[test]
fn a_foreground_agent_ends_with_its_result_or_its_cut_turn() {
    let call = agent_call("toolu_fg", json!({"description": "Look", "prompt": "Look."}));
    let none = AgentFiles::default();
    let done = settled(call.clone(), "completed", "Found it.");
    let (spawned, after) = records(&done, "chat", &none).unwrap();
    assert!(spawned.get("background").is_none());
    assert_eq!(after.unwrap()["state"], "completed");
    let failed = settled(call.clone(), "failed", "API Error: overloaded");
    let after = records(&failed, "chat", &none).unwrap().1.unwrap();
    assert_eq!(after["state"], "failed");
    assert_eq!(after["error"], "API Error: overloaded");
    // No result: the turn was cut off, which stopped it.
    assert_eq!(records(&call, "chat", &none).unwrap().1.unwrap()["state"], "cancelled");
}

#[test]
fn only_agent_calls_are_subagents() {
    let mut call = crate::claude_stdio::tool_call_fields("Bash", &json!({"command": "ls"}));
    call.as_object_mut().unwrap().remove("content");
    let tool = PastTool {
        id: "toolu_sh".into(),
        call,
        done: json!({"status": "completed", "content": []}),
        started_at: None,
        ended_at: None,
        proposed: None,
    };
    assert!(records(&tool, "chat", &AgentFiles::default()).is_none());
}

#[test]
fn an_adopted_transcripts_agent_calls_read_as_subagents() {
    let dir = dir("read");
    let file = background_session(&dir, [true, true, false]);
    let turns = crate::adopt_replay::read("claude", &file);
    let files = AgentFiles::beside(&file);
    let tools = &turns.last().unwrap().tools;
    assert_eq!(tools.len(), 3);
    let got: Vec<(Value, Option<Value>)> =
        tools.iter().map(|t| records(t, "chat", &files).unwrap()).collect();
    for (i, (spawned, _)) in got.iter().enumerate() {
        assert_eq!(spawned["task"], format!("Helper {} checks part {}", i + 1, i + 1));
        assert_eq!(spawned["background"], true);
    }
    let ends: Vec<(&str, &str)> = got
        .iter()
        .map(|(_, after)| {
            let after = after.as_ref().unwrap();
            (after["sessionUpdate"].as_str().unwrap(), after["agentId"].as_str().unwrap())
        })
        .collect();
    let public = |i: u64| format!("a{:016x}", 0xa11ce000u64 + i);
    assert_eq!(
        ends,
        [
            ("subagent_state_update", public(1).as_str()),
            ("subagent_state_update", public(2).as_str()),
            ("subagent_progress", public(3).as_str()),
        ]
    );
    let _ = std::fs::remove_dir_all(dir);
}
