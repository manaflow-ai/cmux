use super::*;

#[test]
fn a_background_read_only_gets_its_own_completed_output_without_opening_paths() {
    let mut h = report_during_question();
    let file = "/tmp/qa/tasks/never-open-this.output";
    let seq = h.agents.inner.lock().unwrap().events["s2"]
        .last()
        .unwrap()
        .seq;
    h.agents
        .inner
        .lock()
        .unwrap()
        .finished_output
        .insert(("s2".into(), seq, file.into()), "BLUE-810".into());
    for (session, tool, path, expected) in [
        ("s1", "Read", file, false),
        ("s2", "Bash", file, false),
        ("s2", "Read", "/tmp/no", false),
        ("", "Read", file, false),
        ("s2", "Read", file, true),
    ] {
        let (reply, rx) = std::sync::mpsc::channel();
        let input = Input::RightsHook {
            phase: "pre".into(),
            payload: serde_json::json!({"tool_name":tool,"tool_input":{"file_path":path}}),
            reply,
        };
        h.brain.step(if session.is_empty() {
            input
        } else {
            Input::TurnTool {
                session: session.into(),
                call: Box::new(input),
            }
        });
        let answer = rx.recv_timeout(Duration::from_secs(3)).unwrap();
        let output = &answer["hookSpecificOutput"];
        assert_eq!(output["permissionDecision"], "deny");
        assert_eq!(
            serde_json::to_string(output).unwrap().contains("BLUE-810"),
            expected,
            "{session} {tool} {answer}"
        );
    }
    h.agents.hold(false);
    h.agents.release();
    h.settle_posts();
    assert_eq!(posted(&h, "BLUE-810"), 0);
}
