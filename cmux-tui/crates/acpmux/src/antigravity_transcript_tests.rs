use super::*;
use std::io::Write;

const PARENT: &str = "f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d";

#[test]
fn tail_tracks_tokens_tools_background_tasks_and_real_completion()
-> Result<(), Box<dyn std::error::Error>> {
    let dir =
        std::env::temp_dir().join(format!("acpmux-agy-transcript-tail-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir)?;
    let path = dir.join("transcript.jsonl");

    let mut f = std::fs::File::create(&path)?;
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 0,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-16T07:28:21Z",
            "content": "<SYSTEM_MESSAGE>\n[Message] sender=f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d content=Check repo\n</SYSTEM_MESSAGE>"
        })
    )?;
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-16T07:28:22Z",
            "model": "gemini-4-neon-high",
            "input_tokens": 1000,
            "cache_read_tokens": 500,
            "output_tokens": 200,
            "tool_calls": [
                {"name": "run_command", "args": {"CommandLine": "\"cargo test\"", "toolSummary": "\"Run unit tests\""}}
            ]
        })
    )?;
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 2,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "RUNNING",
            "created_at": "2026-12-16T07:28:30Z",
            "content": "Tool is running as a background task with task id: child/task-2\nLog: /tmp/t.log"
        })
    )?;
    // Child pauses with a text response while background task is open -> MUST stay Running.
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 3,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-16T07:28:35Z",
            "model": "gemini-4-neon-high",
            "input_tokens": 100,
            "cache_read_tokens": 1000,
            "output_tokens": 20,
            "content": "Waiting for unit tests."
        })
    )?;
    f.flush()?;

    let mut tail = TranscriptTail::default();
    let mut reader = std::fs::File::open(&path)?;
    assert!(tail.poll_file(&mut reader, Some(PARENT))?);
    assert_eq!(tail.snapshot().state, ChildState::Running);
    assert_eq!(tail.snapshot().tokens, 2820);
    assert_eq!(tail.snapshot().tool_uses, 1);
    assert_eq!(tail.snapshot().action.as_deref(), Some("Run unit tests"));
    assert_eq!(tail.snapshot().model.as_deref(), Some("gemini-4-neon-high"));
    assert!(tail.snapshot().started_at_ms.is_some());

    // No new bytes -> poll_file is a no-op.
    assert!(!tail.poll_file(&mut reader, Some(PARENT))?);

    // Background task finishes, child sends final report to parent, then ends turn.
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 4,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-16T07:29:00Z",
            "content": "Task id \"child/task-2\" finished with result: ok"
        })
    )?;
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 5,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-16T07:29:02Z",
            "model": "gemini-4-neon-high",
            "input_tokens": 200,
            "cache_read_tokens": 1200,
            "output_tokens": 80,
            "tool_calls": [
                {"name": "send_message", "args": {"Recipient": format!("\"{PARENT}\""), "Message": "\"All 12 tests passed.\""}}
            ]
        })
    )?;
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 6,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-12-16T07:29:03Z",
            "content": format!("Message sent to \"{PARENT}\".")
        })
    )?;
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 7,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-16T07:29:04Z",
            "model": "gemini-4-neon-high",
            "input_tokens": 50,
            "cache_read_tokens": 1300,
            "output_tokens": 10,
            "content": "Done."
        })
    )?;
    f.flush()?;

    assert!(tail.poll_file(&mut reader, Some(PARENT))?);
    assert_eq!(tail.snapshot().state, ChildState::Completed);
    assert_eq!(tail.snapshot().tool_uses, 2);
    assert_eq!(tail.snapshot().tokens, 5660);
    assert_eq!(tail.snapshot().result.as_deref(), Some("All 12 tests passed."));
    assert_eq!(tail.snapshot().last_message.as_deref(), Some("All 12 tests passed."));

    // Parent sends a follow-up message -> child transitions back to Running.
    writeln!(
        f,
        "{}",
        json!({
            "step_index": 8,
            "source": "SYSTEM",
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-16T07:30:00Z",
            "content": "<SYSTEM_MESSAGE>\n[Message] sender=f7e3c3e6-c5ce-40f0-99b6-916dd8839f1d content=Now run clippy\n</SYSTEM_MESSAGE>"
        })
    )?;
    f.flush()?;
    assert!(tail.poll_file(&mut reader, Some(PARENT))?);
    assert_eq!(tail.snapshot().state, ChildState::Running);

    let _ = std::fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn replay_converts_antigravity_steps_into_acp_updates_and_pairs_results() {
    let lines = vec![
        json!({
            "step_index": 0,
            "type": "SYSTEM_MESSAGE",
            "content": "<SYSTEM_MESSAGE>\n[Message] sender=parent content=Inspect subagents.rs\n</SYSTEM_MESSAGE>"
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "thinking": "Reading the file first.",
            "content": "Checking subagents.rs.",
            "tool_calls": [
                {"name": "read_file", "args": {"Path": "\"/repo/src/subagents.rs\"", "StartLine": "1"}}
            ]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "exit_code": 0,
            "content": "1: //! Subagent attribution"
        }),
    ];
    let per_line = replay(&lines, 0);
    assert_eq!(per_line.len(), 3);
    assert_eq!(
        per_line.first().and_then(|v| v.first()).map(|u| &u["sessionUpdate"]),
        Some(&json!("user_message_chunk"))
    );
    assert_eq!(
        per_line.first().and_then(|v| v.first()).and_then(|u| u.pointer("/content/text")),
        Some(&json!("Inspect subagents.rs"))
    );
    let step1 = per_line.get(1).map(Vec::as_slice).unwrap_or(&[]);
    assert_eq!(step1.len(), 3, "{step1:?}");
    assert_eq!(step1.first().map(|u| &u["sessionUpdate"]), Some(&json!("agent_thought_chunk")));
    assert_eq!(step1.get(1).map(|u| &u["sessionUpdate"]), Some(&json!("agent_message_chunk")));
    assert_eq!(step1.get(2).map(|u| &u["sessionUpdate"]), Some(&json!("tool_call")));
    assert_eq!(step1.get(2).map(|u| &u["toolCallId"]), Some(&json!("step-1-0")));
    assert_eq!(step1.get(2).map(|u| &u["kind"]), Some(&json!("read")));
    assert_eq!(step1.get(2).map(|u| &u["title"]), Some(&json!("Read subagents.rs")));
    assert_eq!(
        step1.get(2).and_then(|u| u.pointer("/rawInput/Path")),
        Some(&json!("/repo/src/subagents.rs"))
    );
    // Page starting at line 2 still pairs with step-1-0 from line 1.
    let page = replay(&lines, 2);
    assert_eq!(page.len(), 1);
    let step2 = page.first().and_then(|v| v.first());
    assert_eq!(step2.map(|u| &u["sessionUpdate"]), Some(&json!("tool_call_update")));
    assert_eq!(step2.map(|u| &u["toolCallId"]), Some(&json!("step-1-0")));
    assert_eq!(step2.map(|u| &u["status"]), Some(&json!("completed")));
    assert_eq!(
        step2.and_then(|u| u.pointer("/content/0/content/text")),
        Some(&json!("1: //! Subagent attribution"))
    );
}

#[test]
fn replay_normalizes_run_command_and_file_locations() {
    let lines = vec![json!({
        "step_index": 1,
        "type": "PLANNER_RESPONSE",
        "tool_calls": [
            {"name": "run_command", "args": {"CommandLine": "\"git status\"", "toolSummary": "\"Git status\""}},
            {"name": "read_file", "args": {"Path": "\"/repo/src/lib.rs\""}}
        ]
    })];
    let per_line = replay(&lines, 0);
    let calls = per_line.first().map(Vec::as_slice).unwrap_or(&[]);
    assert_eq!(calls.len(), 2, "{calls:?}");
    assert_eq!(calls[0].pointer("/rawInput/command"), Some(&json!("git status")));
    assert_eq!(calls[1].pointer("/locations/0/path"), Some(&json!("/repo/src/lib.rs")));
}

#[test]
fn replay_preserves_created_at_timestamps_in_acpmux_meta() {
    let lines = vec![
        json!({
            "step_index": 0,
            "type": "SYSTEM_MESSAGE",
            "created_at": "2026-12-21T14:00:00Z",
            "content": "<SYSTEM_MESSAGE>\n[Message] sender=parent content=Check timestamps\n</SYSTEM_MESSAGE>"
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "created_at": "2026-12-21T14:00:05Z",
            "thinking": "Inspecting.",
            "content": "Running command.",
            "tool_calls": [
                {"name": "run_command", "args": {"CommandLine": "\"git status\""}}
            ]
        }),
        json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "exit_code": 0,
            "created_at": "2026-12-21T14:00:12Z",
            "content": "clean"
        }),
        json!({
            "step_index": 3,
            "type": "PLANNER_RESPONSE",
            "content": "No timestamp line."
        }),
    ];
    let per_line = replay(&lines, 0);
    let t0 = parse_rfc3339_ms("2026-12-21T14:00:00Z").unwrap();
    let t1 = parse_rfc3339_ms("2026-12-21T14:00:05Z").unwrap();
    let t2 = parse_rfc3339_ms("2026-12-21T14:00:12Z").unwrap();
    assert_eq!(per_line[0][0].pointer("/_meta/acpmux/at"), Some(&json!(t0)));
    assert_eq!(per_line[1].len(), 3);
    for update in &per_line[1] {
        assert_eq!(update.pointer("/_meta/acpmux/at"), Some(&json!(t1)));
    }
    assert_eq!(per_line[2][0].pointer("/_meta/acpmux/at"), Some(&json!(t2)));
    assert_eq!(per_line[3][0].pointer("/_meta/acpmux/at"), None);
}

#[test]
fn tail_classifies_error_message_failed_and_cancelled_while_ignoring_generic_tool_errors() {
    // A failed GENERIC tool call does not terminate the child subagent.
    let mut running = TranscriptTail::default();
    running.ingest_jsonl(
        concat!(
            r#"{"step_index":0,"type":"USER_INPUT","status":"DONE"}"#,
            "\n",
            r#"{"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command"}]}"#,
            "\n",
            r#"{"step_index":2,"type":"GENERIC","status":"ERROR","exit_code":1,"content":"command failed"}"#,
            "\n"
        ),
        None,
    );
    assert_eq!(running.snapshot().state, ChildState::Running);

    // ERROR_MESSAGE settles as Failed with its error detail.
    let mut err_msg = TranscriptTail::default();
    err_msg.ingest_jsonl(
        r#"{"step_index":1,"type":"ERROR_MESSAGE","status":"ERROR","error":"rate limited","created_at":"2026-12-18T04:01:00Z"}"#,
        None,
    );
    assert_eq!(err_msg.snapshot().state, ChildState::Failed(Some("rate limited".into())));

    // PLANNER_RESPONSE with FAILED / CANCELLED / CANCELED settles even if tool_calls is present.
    for (status, expected) in [
        ("FAILED", ChildState::Failed(Some("aborted".into()))),
        ("CANCELLED", ChildState::Cancelled),
        ("CANCELED", ChildState::Cancelled),
    ] {
        let mut tail = TranscriptTail::default();
        let line = json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": status,
            "content": "aborted",
            "tool_calls": [{"name": "read_file"}]
        });
        tail.ingest_line(&line, None);
        assert_eq!(tail.snapshot().state, expected, "status={status}");
    }
}

#[test]
fn tail_stays_running_while_waiting_for_dependents_across_child_and_timeout_notices() {
    let mut tail = TranscriptTail::default();
    let child_1 = "11111111-1111-1111-1111-111111111111";

    tail.ingest_line(
        &json!({
            "step_index": 0,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] sender={PARENT} content=Coordinate 2 helpers\n</SYSTEM_MESSAGE>")
        }),
        Some(PARENT),
    );
    tail.ingest_line(
        &json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                {"name": "send_message", "args": {"Recipient": format!("\"{PARENT}\""), "Message": "\"Started 2 helpers\""}},
                {"name": "invoke_subagent", "args": {"Role": "\"Helper 1\""}},
                {"name": "invoke_subagent", "args": {"Role": "\"Helper 2\""}}
            ]
        }),
        Some(PARENT),
    );
    tail.ingest_line(
        &json!({
            "step_index": 2,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Waiting for both helpers to finish."
        }),
        Some(PARENT),
    );
    assert_eq!(tail.snapshot().state, ChildState::Running);

    tail.ingest_line(
        &json!({
            "step_index": 3,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-18T05:00:00Z sender={child_1} priority=MESSAGE_PRIORITY_HIGH content=Helper 1 done\n</SYSTEM_MESSAGE>")
        }),
        Some(PARENT),
    );
    tail.ingest_line(
        &json!({
            "step_index": 4,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Got Helper 1 update, still waiting on Helper 2."
        }),
        Some(PARENT),
    );
    assert_eq!(
        tail.snapshot().state,
        ChildState::Running,
        "child/peer SYSTEM_MESSAGE must not clear used_async_waiter"
    );

    tail.ingest_line(
        &json!({
            "step_index": 5,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "Task id \"child/task-9\" is still running after 30s."
        }),
        Some(PARENT),
    );
    tail.ingest_line(
        &json!({
            "step_index": 6,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Still waiting."
        }),
        Some(PARENT),
    );
    assert_eq!(tail.snapshot().state, ChildState::Running);

    tail.ingest_line(
        &json!({
            "step_index": 7,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [
                {"name": "send_message", "args": {"Recipient": format!("\"{PARENT}\""), "Message": "\"Both helpers finished.\""}}
            ]
        }),
        Some(PARENT),
    );
    tail.ingest_line(
        &json!({
            "step_index": 8,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "All done."
        }),
        Some(PARENT),
    );
    assert_eq!(tail.snapshot().state, ChildState::Completed);
    assert_eq!(tail.snapshot().result.as_deref(), Some("Both helpers finished."));
}

#[test]
fn records_multiple_parent_messages_across_wakeups_and_ignores_peer_sends() {
    let mut tail = TranscriptTail::default();
    let parent = "parent-conv-1";
    let peer = "peer-conv-2";
    tail.ingest_line(
        &json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-18T10:00:10Z",
            "tool_calls": [
                {"name": "send_message", "args": {"Recipient": format!("\"{peer}\""), "Message": "\"Peer note\""}},
                {"name": "send_message", "args": {"Recipient": format!("\"{parent}\""), "Message": "\"First report back\""}}
            ]
        }),
        Some(parent),
    );
    tail.ingest_line(
        &json!({
            "step_index": 2,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-18T10:00:12Z",
            "content": "Done round 1"
        }),
        Some(parent),
    );
    assert_eq!(tail.snapshot().state, ChildState::Completed);
    // Parent wakes child with follow-up; prior parent_messages must stay preserved.
    tail.mark_running();
    tail.ingest_line(
        &json!({
            "step_index": 3,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-18T10:01:00Z",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] sender={parent} content=Check second detail\n</SYSTEM_MESSAGE>")
        }),
        Some(parent),
    );
    tail.ingest_line(
        &json!({
            "step_index": 4,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-18T10:01:20Z",
            "tool_calls": [
                {"name": "send_message", "args": {"Recipient": format!("\"{parent}\""), "Message": "\"Second report back\""}}
            ]
        }),
        Some(parent),
    );
    let msgs = &tail.snapshot().parent_messages;
    assert_eq!(msgs.len(), 2);
    assert_eq!(msgs[0].step, 1);
    assert_eq!(msgs[0].call_index, 1);
    assert_eq!(msgs[0].text, "First report back");
    assert!(msgs[0].at_ms.is_some());
    assert_eq!(msgs[1].step, 4);
    assert_eq!(msgs[1].call_index, 0);
    assert_eq!(msgs[1].text, "Second report back");
    assert!(msgs[1].at_ms.is_some());
}

#[test]
fn unescapes_truncated_json_send_message_in_parent_messages_and_replay_args() {
    let mut tail = TranscriptTail::default();
    let parent = "parent-conv-trunc";
    // Compact transcript.jsonl truncates long JSON-quoted tool args before the closing quote
    // and appends `\n<truncated N bytes>`.
    let truncated_msg = "\"Wave 49A shipped and verified on Linux — Ready-for-Review PR is live!\\n\\n### PR & Branch\\n- PR: #123\\n- Branch: `feat/foo`\\nci te\n<truncated 603 bytes>";
    let line = json!({
        "step_index": 5,
        "type": "PLANNER_RESPONSE",
        "status": "DONE",
        "created_at": "2026-12-20T01:00:00Z",
        "tool_calls": [
            {
                "name": "send_message",
                "args": {
                    "Recipient": format!("\"{parent}\""),
                    "Message": truncated_msg
                }
            }
        ]
    });
    tail.ingest_line(&line, Some(parent));
    tail.ingest_line(
        &json!({
            "step_index": 6,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Done."
        }),
        Some(parent),
    );

    let expected = "Wave 49A shipped and verified on Linux — Ready-for-Review PR is live!\n\n### PR & Branch\n- PR: #123\n- Branch: `feat/foo`\nci te\n\n<truncated 603 bytes>";
    let snap = tail.snapshot();
    assert_eq!(snap.parent_messages.len(), 1);
    assert_eq!(snap.parent_messages[0].text, expected);
    assert_eq!(snap.last_message.as_deref(), Some(expected));
    assert_eq!(snap.result.as_deref(), Some(expected));

    // decode_args (used for replayed tool_call rawInput) must also unescape truncated args.
    let decoded = decode_args(line["tool_calls"][0].get("args"));
    assert_eq!(decoded["Recipient"], json!(parent));
    assert_eq!(decoded["Message"], json!(expected));
}

#[test]
fn unwrap_json_string_handles_escapes_surrogates_mid_escape_truncation_and_normal_quotes() {
    // Escaped quotes, backslashes, tabs, and UTF-16 surrogate pairs (including plane 2 U+20000).
    assert_eq!(
        unwrap_json_string(
            "\"Rocket \\uD83D\\uDE80 \\uD840\\uDC00 \\\"ok\\\" \\\\path\\t1\n<truncated 12 bytes>"
        ),
        "Rocket 🚀 𠀀 \"ok\" \\path\t1\n\n<truncated 12 bytes>"
    );
    // Mid-escape truncations are dropped cleanly instead of failing back to raw JSON.
    assert_eq!(
        unwrap_json_string("\"Hello\\nworld\\\n<truncated 5 bytes>"),
        "Hello\nworld\n\n<truncated 5 bytes>"
    );
    assert_eq!(
        unwrap_json_string("\"Hello\\nworld\\u12\n<truncated 5 bytes>"),
        "Hello\nworld\n\n<truncated 5 bytes>"
    );
    assert_eq!(
        unwrap_json_string("\"Rocket \\uD83D\n<truncated 5 bytes>"),
        "Rocket \n\n<truncated 5 bytes>"
    );
    assert_eq!(
        unwrap_json_string("\"Rocket \\uD83D\\uDE\n<truncated 5 bytes>"),
        "Rocket \n\n<truncated 5 bytes>"
    );
    // CRLF truncation marker and single-line truncated string with no escapes.
    assert_eq!(
        unwrap_json_string("\"Long single line\r\n<truncated 99 bytes>"),
        "Long single line\n\n<truncated 99 bytes>"
    );
    // Normal non-JSON prose starting with a quotation mark stays untouched.
    assert_eq!(unwrap_json_string("\"Hello\" world"), "\"Hello\" world");
    assert_eq!(unwrap_json_string("\"Hello"), "\"Hello");
    // Valid complete JSON string still unwraps via serde_json.
    assert_eq!(unwrap_json_string("\"Line 1\\nLine 2\""), "Line 1\nLine 2");
}

#[test]
fn strip_leaked_system_message_cuts_hallucinated_turn_but_keeps_fenced_and_inline_mentions() {
    let real = "Routed `CAP_SYS_ADMIN` `exportd` probe back for v2.";
    let leaked = format!(
        "{real}\n\nuser\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:15:39Z sender=11111111-2222-3333-4444-555555555555 priority=MESSAGE_PRIORITY_HIGH content=Wave 265B complete\n</SYSTEM_MESSAGE>"
    );
    assert_eq!(strip_leaked_system_message(&leaked), real);

    let only_leak = "user\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:20:49Z sender=task-449 content=done\n</SYSTEM_MESSAGE>";
    assert_eq!(strip_leaked_system_message(only_leak), "");

    let inline = "Leaked raw as `user\\nThe following is a <SYSTEM_MESSAGE>...` inside the block.";
    assert_eq!(strip_leaked_system_message(inline), inline);

    let fenced = "Example:\n```\nuser\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] sender=abc content=hi\n</SYSTEM_MESSAGE>\n```\nDone.";
    assert_eq!(strip_leaked_system_message(fenced), fenced);
}

#[test]
fn replay_and_tail_strip_leaked_system_message_from_planner_response() {
    let leaked_content = "PR #5266 v2 is back in re-review + CI!\n\nuser\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:20:49Z sender=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/task-449 priority=MESSAGE_PRIORITY_HIGH content=Task finished\n</SYSTEM_MESSAGE>";
    let only_leak = "user\nThe following is a <SYSTEM_MESSAGE> not actually sent by the user. It is provided by the system as important information to pay attention to.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-26T15:20:49Z sender=task-449 content=Task finished\n</SYSTEM_MESSAGE>";

    let lines = vec![
        json!({
            "step_index": 0,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": leaked_content
        }),
        json!({
            "step_index": 1,
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": only_leak
        }),
    ];

    let replayed = replay(&lines, 0);
    assert_eq!(replayed.len(), 2);
    assert_eq!(replayed[0].len(), 1);
    assert_eq!(replayed[0][0]["sessionUpdate"], json!("agent_message_chunk"));
    assert_eq!(replayed[0][0]["content"]["text"], json!("PR #5266 v2 is back in re-review + CI!"));
    assert!(
        replayed[1].is_empty(),
        "all-leaked PLANNER_RESPONSE should emit no agent_message_chunk"
    );

    let mut tail = TranscriptTail::default();
    tail.ingest_line(&lines[0], None);
    assert_eq!(
        tail.snapshot().last_message.as_deref(),
        Some("PR #5266 v2 is back in re-review + CI!")
    );
}
