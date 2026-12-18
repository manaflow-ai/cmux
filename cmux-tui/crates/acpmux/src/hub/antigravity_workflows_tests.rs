use super::*;

const LIVE: &str = "- [phase] Land PRs\n\
- [agent:self] Land #86407: running (a7b0b963-b8ce-44ab-8d68-bebd3578aab7)\n\
- [agent:self] Land #86419: running (42d6d751-64c5-4982-8553-03e92d41bea2)\n";

const DONE: &str = "- [phase] Probe A\n\
- hello from probe\n\
- [agent:self] Probe 1: done (71b85f7e-8fd0-4bed-b05a-f84a8d1a9092): \"ok1\"\n\
- [agent:self] Fix (ci): failed (d885a8c1-4ed4-4e98-a352-26d911ec0855): boom (x)\n\
- [phase] Probe B\n\
- results ['ok1']\n\
- [agent:flash] Probe fail: done (198c4f1f-7dfd-4b8e-891c-c538bcac11d1): {\"x\":\"5\"}\n\
Output:\n\
done\n";

#[test]
fn live_log_reads_its_phase_and_running_agents() {
    let log = parse_log(LIVE);
    assert_eq!(log.phases, vec!["Land PRs"]);
    assert_eq!(log.agents.len(), 2);
    assert_eq!(log.agents[0].label, "Land #86407");
    assert_eq!(log.agents[0].state, "running");
    assert_eq!(log.agents[0].phase, Some(0));
    assert_eq!(log.agents[0].conversation.as_deref(), Some("a7b0b963-b8ce-44ab-8d68-bebd3578aab7"));
    assert_eq!(log.output, None);
}

#[test]
fn finished_log_reads_results_phases_and_output() {
    let log = parse_log(DONE);
    assert_eq!(log.phases, vec!["Probe A", "Probe B"]);
    let states: Vec<_> = log.agents.iter().map(|a| (a.label.as_str(), a.state, a.phase)).collect();
    assert_eq!(
        states,
        vec![
            ("Probe 1", "completed", Some(0)),
            ("Fix (ci)", "failed", Some(0)),
            ("Probe fail", "completed", Some(1))
        ]
    );
    assert_eq!(log.agents[0].result.as_deref(), Some("\"ok1\""));
    assert_eq!(log.agents[1].result.as_deref(), Some("boom (x)"));
    assert_eq!(log.agents[2].kind, "flash");
    assert_eq!(log.action.as_deref(), Some("results ['ok1']"));
    assert_eq!(log.output.as_deref(), Some("done"));
}

#[test]
fn agent_without_a_conversation_yet_still_reads() {
    let log = parse_log("- [agent:self] Review: pending\n");
    assert_eq!(log.agents[0].state, "queued");
    assert_eq!(log.agents[0].conversation, None);
    assert_eq!(log.agents[0].phase, None);
}

#[test]
fn progress_counts_match_its_agents() {
    let update = progress_update("call_1", "wf_task-9", &parse_log(DONE));
    assert_eq!(update["sessionUpdate"], "subagent_progress");
    assert_eq!(update["subagentSessionId"], "call_1");
    assert_eq!(update["runId"], "wf_task-9");
    assert_eq!(update["background"], true);
    assert_eq!(update["workflowAgentsFull"], true);
    assert_eq!(update["agents"], json!({"done": 2, "started": 3, "failed": 1}));
    assert_eq!(
        update["phases"],
        json!([{"index": 0, "title": "Probe A"}, {"index": 1, "title": "Probe B"}])
    );
    let first = &update["workflowAgents"][0];
    assert_eq!(first["label"], "Probe 1");
    assert_eq!(first["state"], "completed");
    assert_eq!(first["phaseIndex"], 0);
    assert_eq!(first["phase"], "Probe A");
    assert_eq!(first["agentId"], "71b85f7e-8fd0-4bed-b05a-f84a8d1a9092");
}

fn notice(task: &str, body: &str) -> String {
    let content = format!("Task id \"{task}\" {body}\nLog: file:///x/{task}.log");
    json!({"step_index": 7, "source": "SYSTEM", "content": content}).to_string()
}

#[test]
fn parent_transcript_gives_the_end() {
    let task = "a31bf018-9d63-4e48-ae04-e418f8478d88/task-104";
    let failed = notice(
        task,
        "failed with result:\nEncountered error in tool execution: workflow execution failed (line 3): RuntimeError: probe boom\nTraceback",
    );
    let text = format!("{{\"step_index\":1}}\n{failed}\n");
    let end = find_end(&text, task).expect("failed end");
    assert!(end.failed);
    assert_eq!(
        end.text.as_deref(),
        Some(
            "Encountered error in tool execution: workflow execution failed (line 3): RuntimeError: probe boom"
        )
    );
    let update = end_update("call_1", &end, None);
    assert_eq!(update["state"], "failed");
    assert!(update["error"].as_str().unwrap().contains("probe boom"));

    let done = notice(
        task,
        "finished with result:\nDuration: 11s\nWorkflow \"P\" completed.\nLogs:\n- a\nOutput:\nall done",
    );
    let end = find_end(&done, task).expect("finished end");
    assert!(!end.failed);
    assert_eq!(end.text.as_deref(), Some("all done"));
    assert_eq!(end_update("call_1", &end, None)["lastMessage"], "all done");

    assert_eq!(find_end(&done, "a31bf018-9d63-4e48-ae04-e418f8478d88/task-10"), None);
}
