use super::*;

/// Claude Code's lines for a stopped call: its rejected result, then the interrupt entry.
fn stopped_lines(at: &str) -> String {
    let result = json!({"type": "user", "timestamp": at, "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "toolu_1", "is_error": true, "content":
            "The user doesn't want to proceed with this tool use. The tool use was rejected (eg. if it was a file edit, the new_string was NOT written to the file). STOP what you are doing and wait for the user to tell you how to proceed."}]}});
    let marker = json!({"type": "user", "message": {"role": "user", "content": [
        {"type": "text", "text": "[Request interrupted by user for tool use]"}]}});
    format!("{result}\n{marker}\n")
}

fn call_line() -> String {
    json!({"type": "assistant", "message": {"content": [
        {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "ls"}}]}})
    .to_string()
}

fn report(text: &str) -> String {
    json!({"type": "assistant", "message": {"content": [{"type": "text", "text": text}]}})
        .to_string()
}

fn ok_result() -> String {
    json!({"type": "user", "message": {"content": [
        {"type": "tool_result", "tool_use_id": "toolu_2", "content": "done"}]}})
    .to_string()
}

/// A lead's transcript and its stopped subagent's, in a scratch folder.
fn layout(sub: &str) -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().unwrap();
    let lead = dir.path().join("s1.jsonl");
    std::fs::write(&lead, "").unwrap();
    std::fs::create_dir_all(dir.path().join("s1/subagents")).unwrap();
    std::fs::write(dir.path().join("s1/subagents/agent-a201aa1ef075b4ce8.jsonl"), sub).unwrap();
    (dir, lead)
}

fn send(lead: &Path, to: &str) -> Value {
    json!({"hook_event_name": "PreToolUse", "tool_name": "SendMessage",
        "transcript_path": lead, "tool_input": {"to": to, "message": "Go now."}})
}

/// The incident (2026-12-08 08:56Z): the lead's TaskStop cut helper a201aa1e's Bash call; its
/// "go now" then reached a helper that held "for your go-ahead". Now the message says the stop
/// was not a person's order.
#[test]
fn a_message_to_a_stopped_subagent_lifts_the_stop() {
    let sub = format!(
        "{}\n{}{}\n",
        call_line(),
        stopped_lines("2026-12-08T08:55:50.713Z"),
        report("Goal not met. When you interrupted my last command, I stopped.")
    );
    let (_dir, lead) = layout(&sub);
    let answer = send_message_answer(&send(&lead, "a201aa1ef075b4ce8")).expect("noted");
    let out = &answer["hookSpecificOutput"];
    assert!(out.get("permissionDecision").is_none(), "asked or allowed as before");
    let message = out["updatedInput"]["message"].as_str().unwrap();
    assert!(message.starts_with(STOP_LIFTED_NOTE) && message.ends_with("Go now."), "{message}");
    assert_eq!(out["updatedInput"]["to"], "a201aa1ef075b4ce8");
}

#[test]
fn a_subagent_whose_last_call_ran_gets_nothing() {
    let sub =
        format!("{}{}\n{}\n", stopped_lines("2026-12-08T08:55:50Z"), call_line(), ok_result());
    let (_dir, lead) = layout(&sub);
    assert!(send_message_answer(&send(&lead, "a201aa1ef075b4ce8")).is_none());
}

#[test]
fn other_targets_and_subagents_own_sends_get_nothing() {
    let (_dir, lead) = layout(&stopped_lines("2026-12-08T08:55:50Z"));
    // Another session by name, an unknown agent, a path, a subagent's own SendMessage.
    assert!(send_message_answer(&send(&lead, "claude-sr2-coord-old")).is_none());
    assert!(send_message_answer(&send(&lead, "../../etc/passwd")).is_none());
    let mut own = send(&lead, "a201aa1ef075b4ce8");
    own["agent_id"] = json!("a999");
    assert!(send_message_answer(&own).is_none());
    // A message already noted is not noted twice.
    let mut again = send(&lead, "a201aa1ef075b4ce8");
    again["tool_input"]["message"] = json!(format!("{STOP_LIFTED_NOTE}\n\nGo now."));
    assert!(send_message_answer(&again).is_none());
}

#[test]
fn the_note_names_both_agents_that_stop_and_lifts_the_wait() {
    for said in ["The user doesn't want to proceed", "TaskStop", "urgent-steer", "lifts that stop"]
    {
        assert!(STOP_LIFTED_NOTE.contains(said), "{said}");
    }
}

/// The detector: a stop then a report quoting it as the person's counts; one that goes on does
/// not; one within the window after an urgent-steer stop counts as its.
#[test]
fn the_census_counts_misread_stops_and_those_after_urgent_steer() {
    let misread = format!(
        "{}{}\n",
        stopped_lines("2026-12-08T11:31:50Z"),
        report("I won't go on: the user doesn't want to proceed, so I wait for you.")
    );
    let went_on = format!(
        "{}{}\n{}\n{}\n",
        stopped_lines("2026-12-08T12:00:00Z"),
        call_line(),
        ok_result(),
        report("Done: PR merged.")
    );
    let late = format!(
        "{}{}\n",
        stopped_lines("2026-12-08T13:14:50Z"),
        report("Holding for your go-ahead.")
    );
    let log = "\u{1b}[2m2026-12-08T11:31:41.473543Z\u{1b}[0m \u{1b}[33m WARN\u{1b}[0m urgent-steer: a blocker's steer sat unread; stopped the agent's step for it session=x step=1 stopped=true\n\
               2026-12-08T13:00:00Z WARN urgent-steer: a blocker's steer sat unread; stopped the agent's step for it stopped=false\n";
    let stops = urgent_steer_stops(log);
    assert_eq!(stops.len(), 1);
    let none = report("no stop here");
    let got = census(
        [
            ("a".to_owned(), misread.as_str()),
            ("b".to_owned(), went_on.as_str()),
            ("c".to_owned(), late.as_str()),
            ("d".to_owned(), none.as_str()),
        ],
        &stops,
    );
    assert_eq!((got.stopped, got.misread, got.misread_after_urgent_steer), (3, 2, 1));
    assert_eq!(got.examples, vec!["a".to_owned(), "c".to_owned()]);
}
