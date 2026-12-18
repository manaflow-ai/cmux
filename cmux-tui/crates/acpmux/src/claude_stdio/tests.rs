//! Unit tests for the Claude stdio translator.

use super::*;

#[tokio::test]
async fn prompt_becomes_user_line_and_result_answers_it() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let req = Message::request(
        7,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "hi"}]}),
    );
    let Outbound::Lines(lines) = t.outbound(&req).await else { panic!() };
    assert_eq!(lines[0]["type"], "user");
    assert_eq!(lines[0]["message"]["content"][0]["text"], "hi");
    let msgs = t.inbound(&json!({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "yo"}}})).await;
    assert!(
        matches!(&msgs[0], Message::Notification { method, .. } if method == method::SESSION_UPDATE)
    );
    let msgs = t.inbound(&json!({"type": "result", "subtype": "success", "result": "yo"})).await;
    match &msgs[0] {
        Message::Response { id, result, .. } => {
            assert_eq!(*id, Value::from(7));
            assert_eq!(result.as_ref().unwrap()["stopReason"], "end_turn");
        }
        _ => panic!(),
    }
}

#[tokio::test]
async fn streamed_text_with_zero_turn_metadata_ends_the_prompt() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let req = Message::request(
        9,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "warm up"}]}),
    );
    let Outbound::Lines(_) = t.outbound(&req).await else { panic!() };

    // A text-only Claude stream has no whole `assistant` line. Claude Code's
    // result can nevertheless report zero API turns and zero API time, the
    // same metadata used for a resumed process's startup noise.
    t.inbound(&json!({
        "type": "stream_event",
        "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "ready"}}
    }))
    .await;
    let msgs = t
        .inbound(&json!({
            "type": "result",
            "subtype": "success",
            "is_error": false,
            "num_turns": 0,
            "duration_api_ms": 0,
            "result": "ready"
        }))
        .await;
    assert!(
        msgs.iter().any(|m| matches!(
            m,
            Message::Response { id, result: Some(r), .. }
                if id.as_u64() == Some(9) && r["stopReason"] == "end_turn"
        )),
        "streamed text left its prompt open: {msgs:?}"
    );
}

/// Claude Code's stream-json bridge accepts a client `side_question` control
/// request while its main turn is running. It answers with the callback's
/// payload, without an ACP prompt or transcript event.
#[tokio::test]
async fn native_side_question_uses_claude_control_protocol() {
    let t = Translator::new("acp-1".into(), "default", "sonnet", "default");
    t.in_turn.store(true, Ordering::SeqCst);
    let req = Message::request(
        19,
        SIDE_QUESTION,
        json!({
            "question": "what does this function do?",
            "history": [{"question": "earlier", "response": "already answered"}]
        }),
    );
    let Outbound::Lines(lines) = t.outbound(&req).await else { panic!() };
    assert_eq!(
        lines,
        vec![json!({
            "type": "control_request",
            "request_id": "side-19",
            "request": {
                "subtype": "side_question",
                "question": "what does this function do?",
                "history": [{"question": "earlier", "response": "already answered"}]
            }
        })]
    );

    let msgs = t
        .inbound(&json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": "side-19",
                "response": {"response": "It reads the file.", "synthetic": false}
            }
        }))
        .await;
    assert!(matches!(
        &msgs[..],
        [Message::Response { id, result: Some(result), error: None }]
            if *id == 19 && result["response"] == "It reads the file." && result["synthetic"] == false
    ));
}

#[tokio::test]
async fn native_side_question_rejects_missing_answer_callback() {
    let t = Translator::new("acp-1".into(), "default", "sonnet", "default");
    t.in_turn.store(true, Ordering::SeqCst);
    let req = Message::request(20, SIDE_QUESTION, json!({"question": "probe"}));
    let Outbound::Lines(_) = t.outbound(&req).await else { panic!() };
    let msgs = t
        .inbound(&json!({
            "type": "control_response",
            "response": {
                "subtype": "error",
                "request_id": "side-20",
                "error": "side_question is not supported in this context"
            }
        }))
        .await;
    assert!(matches!(
        &msgs[..],
        [Message::Response { id, result: None, error: Some(error) }]
            if *id == 20 && error.message.contains("side_question is not supported")
    ));
}

#[tokio::test]
async fn native_side_question_rejects_an_idle_chat_before_writing_control_request() {
    let t = Translator::new("acp-1".into(), "default", "sonnet", "default");
    let req = Message::request(21, SIDE_QUESTION, json!({"question": "probe"}));
    let Outbound::Reply(Message::Response { id, result: None, error: Some(error) }) =
        t.outbound(&req).await
    else {
        panic!("idle side question must be refused before writing to Claude")
    };
    assert_eq!(id, Value::from(21));
    assert_eq!(error.code, -32601);
    assert!(error.message.contains(SIDE_QUESTION));
}

/// A steer Claude Code reads after the reply it is writing (cx-f51kv): the
/// reply's text and the steer's answer are two API messages, and each chunk
/// names its message, so the pane ends the reply where its message ends.
#[tokio::test]
async fn text_chunks_carry_their_message_id() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let start = |id: &str| json!({"type": "stream_event", "event": {"type": "message_start", "message": {"id": id, "model": "claude-haiku"}}});
    let text = |s: &str| json!({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": s}}});
    let mut ids = Vec::new();
    for line in [start("msg_1"), text("The Sun also rises."), start("msg_2"), text("DONE")] {
        for m in t.inbound(&line).await {
            if let Message::Notification { params, .. } = m
                && let Some(u) = params.as_ref().and_then(|p| p.get("update"))
                && u["sessionUpdate"] == "agent_message_chunk"
            {
                ids.push((u["content"]["text"].clone(), u["messageId"].clone()));
            }
        }
    }
    assert_eq!(
        ids,
        vec![(json!("The Sun also rises."), json!("msg_1")), (json!("DONE"), json!("msg_2"))]
    );
}

/// A slash command Claude Code runs itself (`/permissions`, `/config`,
/// `/clear`) answers in one synthetic line and a result with no turn and no
/// API time, which is also what a resumed process's startup noise looks like.
/// That result ends the prompt; before, the chat stayed running with Stop doing
/// nothing (cosmic-gray, 2026-10-14). Lines as Claude Code 2.1.299 prints them.
#[tokio::test]
async fn a_late_result_for_a_stopped_prompt_ends_only_that_prompt() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id: i64, text: &str| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}]}),
        )
    };
    let answered = |msgs: &[Message], want: i64| {
        msgs.iter().any(|m| matches!(m, Message::Response { id, .. } if *id == want))
    };
    let echo = |lines: &[Value]| json!({"type": "user", "isReplay": true, "uuid": lines[0]["uuid"], "message": lines[0]["message"]});
    let result = json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 2, "duration_api_ms": 900, "result": "done"});

    let Outbound::Lines(first) = t.outbound(&prompt(1, "run the slow build")).await else {
        panic!()
    };
    t.inbound(&echo(&first)).await;
    t.inbound(&json!({"type": "assistant", "message": {"id": "a1", "role": "assistant", "content": [{"type": "text", "text": "building"}]}})).await;
    // Stop: Claude Code is slow to answer the interrupt, so acpmux ends the turn
    // itself (hub/cancel.rs) and sends the next prompt before that result comes.
    let Outbound::Lines(second) = t.outbound(&prompt(2, "name three fruits")).await else {
        panic!()
    };
    let msgs = t.inbound(&result).await;
    assert!(!answered(&msgs, 2), "the stopped turn's result ended the next prompt: {msgs:?}");
    assert!(answered(&msgs, 1), "the stopped prompt stayed open: {msgs:?}");

    t.inbound(&echo(&second)).await;
    t.inbound(&json!({"type": "assistant", "message": {"id": "a2", "role": "assistant", "content": [{"type": "text", "text": "apple"}]}})).await;
    let msgs = t.inbound(&result).await;
    assert!(answered(&msgs, 2), "the next prompt's own result did not end it: {msgs:?}");
}

#[tokio::test]
async fn a_local_command_result_ends_the_prompt() {
    let local_result = |text: &str| json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "result": text});
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id: i64, text: &str| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}]}),
        )
    };
    let answered = |msgs: &[Message], want: i64| {
        msgs.iter().any(|m| {
            matches!(m, Message::Response { id, result: Some(r), .. } if *id == want && r["stopReason"] == "end_turn")
        })
    };

    let Outbound::Lines(_) = t.outbound(&prompt(1, "/permissions")).await else { panic!() };
    let said = "/permissions isn't available in this environment.";
    t.inbound(&json!({"type": "assistant", "local_command_outcome": {"kind": "unavailable_headless"}, "message": {"id": "s1", "model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": said}]}})).await;
    let msgs = t.inbound(&local_result(said)).await;
    assert!(answered(&msgs, 1), "/permissions left its prompt open: {msgs:?}");

    // /clear says nothing: its reset line comes before the empty result.
    let Outbound::Lines(_) = t.outbound(&prompt(2, "/clear")).await else { panic!() };
    t.inbound(&json!({"type": "system", "subtype": "conversation_reset"})).await;
    let msgs = t.inbound(&local_result("")).await;
    assert!(answered(&msgs, 2), "/clear left its prompt open: {msgs:?}");

    // A resumed process's empty result before anything of the turn is still noise.
    let Outbound::Lines(_) = t.outbound(&prompt(3, "hi")).await else { panic!() };
    let msgs = t.inbound(&local_result("")).await;
    assert!(!answered(&msgs, 3), "startup noise ended the prompt: {msgs:?}");
}

/// Claude Code 2.1.303's `/compact`, as it streams it: the compacting status,
/// the boundary, the summary as a synthetic user line, the command's stdout,
/// and a result with no turn and no API time. The prompt ends (before, that
/// result read as startup noise and the chat stayed running), the chat gets a
/// running and a completed `compaction` update, and the summary becomes a
/// `compaction_summary` update. A wrapper's `compact_metadata.reason` is kept.
#[tokio::test]
async fn compact_ends_its_prompt_and_reports_the_compaction() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = Message::request(
        4,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "/compact"}]}),
    );
    let Outbound::Lines(_) = t.outbound(&prompt).await else { panic!() };
    let lines = [
        json!({"type": "system", "subtype": "status", "status": "compacting", "session_id": "s"}),
        json!({"type": "system", "subtype": "status", "status": null, "compact_result": "success", "session_id": "s"}),
        json!({"type": "system", "subtype": "compact_boundary", "session_id": "s", "compact_metadata": {"trigger": "manual", "pre_tokens": 27183, "post_tokens": 2047, "reason": "account_switch"}}),
        json!({"type": "user", "session_id": "s", "parent_tool_use_id": null, "isReplay": false, "isSynthetic": true, "message": {"role": "user", "content": "This session is being continued from a previous conversation. Summary: PLUM-42"}}),
        json!({"type": "user", "session_id": "s", "parent_tool_use_id": null, "isReplay": false, "message": {"role": "user", "content": "<local-command-stdout>Compacted </local-command-stdout>"}}),
        json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "local_command": "compact", "result": ""}),
    ];
    let mut updates = Vec::new();
    let mut ended = false;
    for line in &lines {
        for m in t.inbound(line).await {
            match m {
                Message::Notification { params, .. } => {
                    if let Some(u) = params.as_ref().and_then(|p| p.get("update")) {
                        updates.push(u.clone());
                    }
                }
                Message::Response { id, result: Some(r), .. } if id == 4 => {
                    ended = r["stopReason"] == "end_turn";
                }
                _ => {}
            }
        }
    }
    assert!(ended, "/compact left its prompt open: {updates:?}");
    let kinds: Vec<&str> = updates.iter().filter_map(|u| u["sessionUpdate"].as_str()).collect();
    assert_eq!(kinds, ["compaction", "compaction", "compaction_summary"], "{updates:?}");
    assert_eq!(updates[0]["state"], "running");
    assert_eq!(
        updates[1],
        json!({"sessionUpdate": "compaction", "state": "completed", "trigger": "manual", "reason": "account_switch", "preTokens": 27183, "postTokens": 2047})
    );
    assert_eq!(
        updates[2]["text"],
        "This session is being continued from a previous conversation. Summary: PLUM-42"
    );

    // A synthetic user line after the compaction's result is not a summary.
    let later = json!({"type": "user", "session_id": "s", "parent_tool_use_id": null, "isSynthetic": true, "message": {"role": "user", "content": "hook text"}});
    let msgs = t.inbound(&later).await;
    assert!(
        !msgs.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction_summary")))),
        "{msgs:?}"
    );
}

#[tokio::test]
async fn compact_result_after_replayed_prompt_ends_the_turn() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = Message::request(
        4,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "/compact"}]}),
    );
    let Outbound::Lines(lines) = t.outbound(&prompt).await else { panic!() };
    // Claude Code 2.1.305 replays the command after the boundary and summary.
    t.inbound(&json!({"type": "system", "subtype": "status", "status": "compacting"})).await;
    t.inbound(&json!({"type": "system", "subtype": "status", "status": null, "compact_result": "success"})).await;
    t.inbound(&json!({"type": "system", "subtype": "compact_boundary", "compact_metadata": {"trigger": "manual", "pre_tokens": 716807, "post_tokens": 17414}})).await;
    t.inbound(&json!({"type": "user", "isSynthetic": true, "message": {"role": "user", "content": "This session is being continued from a previous conversation. Summary: PLUM-42"}})).await;
    t.inbound(&json!({"type": "user", "isReplay": true, "uuid": lines[0]["uuid"], "message": lines[0]["message"]})).await;
    let msgs = t.inbound(&json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "local_command": "compact", "result": ""})).await;
    assert!(
        msgs.iter().any(|m| matches!(m, Message::Response { id, result: Some(r), .. } if *id == 4 && r["stopReason"] == "end_turn")),
        "/compact left its prompt open after its replay: {msgs:?}"
    );
    assert!(!t.in_turn.load(Ordering::SeqCst));
    assert_eq!(t.context_used.load(Ordering::SeqCst), 17414);
}

/// The /compact result names no window: the ring still drops to the boundary's size, against the
/// window the last turn named, and does not wait for the next message.
#[tokio::test]
async fn compact_result_drops_the_context_ring_at_once() {
    let ring = |msgs: &[Message]| {
        msgs.iter().find_map(|m| match m {
            Message::Notification { params: Some(p), .. }
                if p["update"]["sessionUpdate"] == "usage_update" =>
            {
                Some(p["update"].clone())
            }
            _ => None,
        })
    };
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    t.inbound(&json!({"type": "stream_event", "event": {"type": "message_start", "message": {"id": "m", "usage": {"input_tokens": 2}}}})).await;
    t.inbound(&json!({"type": "stream_event", "event": {"type": "message_delta", "usage": {"input_tokens": 2, "cache_read_input_tokens": 150_000, "output_tokens": 30}}})).await;
    let msgs = t.inbound(&json!({"type": "result", "subtype": "success", "result": "ok", "num_turns": 1, "modelUsage": {"haiku": {"contextWindow": 200_000}}})).await;
    assert_eq!(ring(&msgs).map(|u| u["used"].clone()), Some(json!(150_002)), "{msgs:?}");
    let prompt = Message::request(
        4,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "/compact"}]}),
    );
    let Outbound::Lines(lines) = t.outbound(&prompt).await else { panic!() };
    t.inbound(&json!({"type": "system", "subtype": "status", "status": "compacting"})).await;
    t.inbound(&json!({"type": "system", "subtype": "status", "status": null, "compact_result": "success"})).await;
    t.inbound(&json!({"type": "system", "subtype": "compact_boundary", "compact_metadata": {"trigger": "manual", "pre_tokens": 150_032, "post_tokens": 17414}})).await;
    t.inbound(&json!({"type": "user", "isReplay": true, "uuid": lines[0]["uuid"], "message": lines[0]["message"]})).await;
    let msgs = t.inbound(&json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "local_command": "compact", "result": ""})).await;
    let update =
        ring(&msgs).unwrap_or_else(|| panic!("/compact left the ring at the old share: {msgs:?}"));
    assert_eq!((update["used"].clone(), update["size"].clone()), (json!(17414), json!(200_000)));
    assert_eq!(update["_meta"]["acpmux"]["compactionDerived"], json!(true));
    // Once per boundary: a later local command's result sends the count no more.
    let msgs = t.inbound(&json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "local_command": "cost", "result": ""})).await;
    assert!(ring(&msgs).is_none(), "{msgs:?}");
}

/// With no window read yet (a resumed chat whose first act is /compact), the result sends no
/// reading rather than one against a window of 0.
#[tokio::test]
async fn compact_result_without_a_known_window_sends_no_ring() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    t.inbound(&json!({"type": "system", "subtype": "compact_boundary", "compact_metadata": {"trigger": "manual", "pre_tokens": 9400, "post_tokens": 900}})).await;
    let msgs = t.inbound(&json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "local_command": "compact", "result": ""})).await;
    assert!(
        !msgs.iter().any(|m| matches!(m, Message::Notification { params: Some(p), .. } if p["update"]["sessionUpdate"] == "usage_update")),
        "{msgs:?}"
    );
}

#[tokio::test]
async fn a_subagent_result_does_not_clear_main_compaction() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    t.inbound(&json!({
        "type": "system",
        "subtype": "status",
        "status": "compacting"
    }))
    .await;
    assert!(t.is_compacting());
    t.inbound(&json!({
        "type": "result",
        "parent_tool_use_id": "tool-subagent",
        "subtype": "success"
    }))
    .await;
    assert!(t.is_compacting(), "a subagent result cleared the main compaction flag");
}

#[tokio::test]
async fn a_cancelled_compaction_result_cannot_end_the_next_echoed_prompt() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id, text| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}]}),
        )
    };
    t.outbound(&prompt(1, "/compact")).await;
    t.inbound(&json!({"type": "system", "subtype": "status", "status": "compacting"})).await;
    t.outbound(&Message::notification(method::SESSION_CANCEL, json!({"sessionId": "acp-1"}))).await;
    assert!(t.is_compacting());
    let Outbound::Lines(lines) = t.outbound(&prompt(2, "continue")).await else { panic!() };
    assert!(!t.is_compacting(), "new prompt inherited stale compaction state");
    let mut echo = lines[0].clone();
    echo["isReplay"] = json!(true);
    t.inbound(&echo).await;
    t.inbound(&json!({"type": "system", "subtype": "compact_boundary", "compact_metadata": {"trigger": "manual"}})).await;
    t.inbound(&json!({"type": "user", "isSynthetic": true, "message": {"role": "user", "content": "old summary"}})).await;
    let old = t.inbound(&json!({"type": "result", "subtype": "success", "num_turns": 0, "duration_api_ms": 0, "result": ""})).await;
    assert!(old.iter().any(|m| matches!(m, Message::Response { id, .. } if id == &json!(1))));
    assert!(
        !old.iter().any(|m| matches!(m, Message::Response { id, .. } if id == &json!(2))),
        "old compaction answered the new prompt: {old:?}"
    );
    t.inbound(&json!({"type": "assistant", "message": {"id": "new-message", "content": [{"type": "text", "text": "new reply"}]}})).await;
    let new =
        t.inbound(&json!({"type": "result", "subtype": "success", "result": "new reply"})).await;
    assert!(new.iter().any(|m| matches!(m, Message::Response { id, result: Some(result), .. } if id == &json!(2) && result["stopReason"] == "end_turn")), "{new:?}");
}

#[tokio::test]
async fn a_failed_cancelled_compaction_cannot_answer_the_replacement_prompt() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id, text| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId":"acp-1","prompt":[{"type":"text","text":text}]}),
        )
    };
    t.outbound(&prompt(1, "/compact")).await;
    t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
    t.outbound(&Message::notification(method::SESSION_CANCEL, json!({"sessionId":"acp-1"}))).await;
    let Outbound::Lines(lines) = t.outbound(&prompt(2, "continue")).await else { panic!() };
    let mut echo = lines[0].clone();
    echo["isReplay"] = json!(true);
    t.inbound(&echo).await;
    t.inbound(&json!({"type":"system","subtype":"status","status":null,"compact_result":"failed","compact_error":"old compaction failed"})).await;
    let old = t
        .inbound(&json!({"type":"result","subtype":"success","num_turns":0,"duration_api_ms":0}))
        .await;
    assert!(old.iter().any(|m| matches!(m, Message::Response { id, .. } if id == &json!(1))));
    assert!(
        !old.iter().any(|m| matches!(m, Message::Response { id, .. } if id == &json!(2))),
        "failed old compaction answered replacement: {old:?}"
    );
    t.inbound(&json!({"type":"assistant","message":{"id":"replacement","content":[{"type":"text","text":"new answer"}]}})).await;
    let new = t.inbound(&json!({"type":"result","subtype":"success","result":"new answer"})).await;
    assert!(new.iter().any(|m| matches!(m, Message::Response { id, result: Some(r), .. } if id == &json!(2) && r["stopReason"] == "end_turn")), "{new:?}");
}

#[tokio::test]
async fn a_new_prompt_clears_a_cancelled_compaction_without_a_result() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id, text| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": text}]}),
        )
    };
    t.outbound(&prompt(1, "/compact")).await;
    t.inbound(&json!({"type": "system", "subtype": "status", "status": "compacting"})).await;
    t.outbound(&Message::notification(method::SESSION_CANCEL, json!({"sessionId": "acp-1"}))).await;
    let Outbound::Lines(lines) = t.outbound(&prompt(2, "continue")).await else { panic!() };
    let mut echo = lines[0].clone();
    echo["isReplay"] = json!(true);
    t.inbound(&echo).await;
    t.inbound(&json!({"type": "assistant", "message": {"id": "new-message", "content": [{"type": "text", "text": "new reply"}]}})).await;
    let result =
        t.inbound(&json!({"type": "result", "subtype": "success", "result": "new reply"})).await;
    assert!(
        result.iter().any(|m| matches!(m, Message::Response { id, result: Some(r), .. } if id == &json!(2) && r["stopReason"] == "end_turn")),
        "{result:?}"
    );
}

#[tokio::test]
async fn a_fresh_compaction_answers_after_a_cancelled_compaction_emits_nothing() {
    for text in ["/compact", "continue"] {
        let t = Translator::new("acp-1".into(), "default", "haiku", "default");
        let prompt = |id, text| {
            Message::request(
                id,
                method::SESSION_PROMPT,
                json!({"sessionId":"acp-1","prompt":[{"type":"text","text":text}]}),
            )
        };
        t.outbound(&prompt(1, "/compact")).await;
        t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
        t.outbound(&Message::notification(method::SESSION_CANCEL, json!({"sessionId":"acp-1"})))
            .await;
        let Outbound::Lines(lines) = t.outbound(&prompt(2, text)).await else { panic!() };
        let mut echo = lines[0].clone();
        echo["isReplay"] = json!(true);
        t.inbound(&echo).await;
        t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
        t.inbound(&json!({"type":"system","subtype":"compact_boundary"})).await;
        let result = t
            .inbound(
                &json!({"type":"result","subtype":"success","num_turns":0,"duration_api_ms":0}),
            )
            .await;
        assert!(result.iter().any(|m| matches!(m, Message::Response { id, result: Some(r), .. } if id == &json!(2) && r["stopReason"] == "end_turn")), "fresh compaction stranded: {result:?}");
        assert!(!t.cancelled_compaction.load(Ordering::SeqCst));
        assert!(!t.cancelled_compaction_boundary.load(Ordering::SeqCst));
    }
}

#[tokio::test]
async fn a_cancelled_boundary_keeps_later_compaction_metadata_fenced() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id, text| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId":"acp-1","prompt":[{"type":"text","text":text}]}),
        )
    };
    t.outbound(&prompt(1, "/compact")).await;
    t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
    t.outbound(&Message::notification(method::SESSION_CANCEL, json!({"sessionId":"acp-1"}))).await;
    let Outbound::Lines(lines) = t.outbound(&prompt(2, "continue")).await else { panic!() };
    let mut echo = lines[0].clone();
    echo["isReplay"] = json!(true);
    t.inbound(&echo).await;
    let stale = t.inbound(&json!({"type":"system","subtype":"compact_boundary","compact_metadata":{"post_tokens":10}})).await;
    assert!(!stale.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction")))), "{stale:?}");
    t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
    let fresh = t.inbound(&json!({"type":"system","subtype":"compact_boundary","compact_metadata":{"post_tokens":9}})).await;
    assert!(!fresh.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction")))), "{fresh:?}");
}

/// After a forced Stop, Claude's untagged boundary cannot identify which
/// compaction ended, even if a fresh running status has already arrived.
#[tokio::test]
async fn a_late_boundary_cannot_complete_a_fresh_running_compaction() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = |id, text| {
        Message::request(
            id,
            method::SESSION_PROMPT,
            json!({"sessionId":"acp-1","prompt":[{"type":"text","text":text}]}),
        )
    };
    t.outbound(&prompt(1, "/compact")).await;
    t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
    t.outbound(&Message::notification(method::SESSION_CANCEL, json!({"sessionId":"acp-1"}))).await;
    let Outbound::Lines(lines) = t.outbound(&prompt(2, "continue")).await else { panic!() };
    let mut echo = lines[0].clone();
    echo["isReplay"] = json!(true);
    t.inbound(&echo).await;
    let running =
        t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
    assert!(running.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/state")) == Some(&json!("running")))));
    t.context_used.store(123, Ordering::SeqCst);
    // Neither the first nor a later untagged boundary is authoritative: the
    // old compaction may emit no boundary at all, so counting does not help.
    for _ in 0..2 {
        let late = t.inbound(&json!({"type":"system","subtype":"compact_boundary","compact_metadata":{"post_tokens":10}})).await;
        assert!(!late.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction")))), "ambiguous completion escaped: {late:?}");
        let summary = t.inbound(&json!({"type":"user","isSynthetic":true,"message":{"role":"user","content":"old summary"}})).await;
        assert!(!summary.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction_summary")))), "ambiguous summary escaped: {summary:?}");
        assert!(t.is_compacting(), "ambiguous boundary cleared the fresh compaction");
        assert_eq!(t.context_used.load(Ordering::SeqCst), 123);
    }
    t.inbound(&json!({"type":"result","subtype":"success","num_turns":0,"duration_api_ms":0}))
        .await;
    t.outbound(&prompt(3, "another prompt")).await;
    t.inbound(&json!({"type":"system","subtype":"status","status":"compacting"})).await;
    let later = t.inbound(&json!({"type":"system","subtype":"compact_boundary"})).await;
    assert!(!later.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction")))), "settlement cleared the metadata fence: {later:?}");
    // A source without cancellation still reports ordinary boundaries (the
    // existing compact_ends_its_prompt_and_reports_the_compaction covers it).
}

#[tokio::test]
async fn a_delayed_cancel_retains_its_compaction_snapshot() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    // The old boundary has already cleared the live flag while Stop waited
    // for its writer. The captured hub state must still fence later metadata.
    assert!(!t.is_compacting());
    t.outbound(&Message::notification(
        method::SESSION_CANCEL,
        json!({"sessionId":"acp-1","_meta":{"acpmux":{"compactionCancelled":true}}}),
    ))
    .await;
    let late = t.inbound(&json!({"type":"system","subtype":"compact_boundary"})).await;
    assert!(!late.iter().any(|m| matches!(m, Message::Notification { params, .. } if params.as_ref().and_then(|p| p.pointer("/update/sessionUpdate")) == Some(&json!("compaction")))), "{late:?}");
}

/// A `/compact` that fails: the compacting status, then a status clearing it
/// with a failed `compact_result`, and the same zero-turn success result. The
/// failed status is the turn's output, so the result ends the prompt rather
/// than read as startup noise, and the chat gets a failed `compaction` that
/// says why (`compact_error`).
#[tokio::test]
async fn a_failed_compact_ends_its_prompt() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let prompt = Message::request(
        5,
        method::SESSION_PROMPT,
        json!({"sessionId": "acp-1", "prompt": [{"type": "text", "text": "/compact"}]}),
    );
    let Outbound::Lines(_) = t.outbound(&prompt).await else { panic!() };
    let lines = [
        json!({"type": "system", "subtype": "status", "status": "compacting", "session_id": "s"}),
        json!({"type": "system", "subtype": "status", "status": null, "compact_result": "failed", "compact_error": "Prompt is too long", "session_id": "s"}),
        json!({"type": "result", "subtype": "success", "is_error": false, "num_turns": 0, "duration_api_ms": 0, "local_command": "compact", "result": ""}),
    ];
    let mut states = Vec::new();
    let mut errors = Vec::new();
    let mut ended = false;
    for line in &lines {
        for m in t.inbound(line).await {
            match m {
                Message::Notification { params, .. } => {
                    if let Some(u) = params.as_ref().and_then(|p| p.get("update")) {
                        states.push(u["state"].clone());
                        errors.push(u.get("error").cloned());
                    }
                }
                Message::Response { id, result: Some(_), .. } if id == 5 => ended = true,
                _ => {}
            }
        }
    }
    assert!(ended, "a failed /compact left its prompt open: {states:?}");
    assert_eq!(states, [json!("running"), json!("failed")]);
    assert_eq!(errors, [None, Some(json!("Prompt is too long"))]);
}

/// The mode menu shows Claude Code's own modes, as Claude Code shows them:
/// its labels, its one-line descriptions and its order (Auto, Manual, Accept
/// edits, Plan, Bypass permissions). acpmux invents none ("Normal", "Full
/// access"); the ids stay Claude Code's `--permission-mode` values.
#[tokio::test]
async fn modes_are_claude_codes_own_labels_descriptions_and_order() {
    let t = Translator::new("acp-1".into(), "bypassPermissions", "haiku", "default");
    let modes = t.modes_value().await;
    assert_eq!(modes["currentModeId"], "bypassPermissions");
    let listed: Vec<(String, String, String)> = modes["availableModes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| {
            let s = |k: &str| m[k].as_str().unwrap_or("").to_owned();
            (s("id"), s("name"), s("description"))
        })
        .collect();
    let want = [
        ("auto", "Auto", "Claude handles permission decisions"),
        ("default", "Manual", "Always ask before making changes"),
        ("acceptEdits", "Accept edits", "Automatically accept all file edits"),
        ("plan", "Plan", "Create a plan before making changes"),
        ("bypassPermissions", "Bypass permissions", "Accepts all permissions"),
    ];
    let want: Vec<(String, String, String)> =
        want.iter().map(|(i, n, d)| (i.to_string(), n.to_string(), d.to_string())).collect();
    assert_eq!(listed, want);
    // The config option offers the same list, in the same order.
    let options = t.config_options_value().await;
    let mode = options.as_array().unwrap().iter().find(|o| o["id"] == "mode").unwrap();
    let values: Vec<&str> =
        mode["options"].as_array().unwrap().iter().filter_map(|o| o["value"].as_str()).collect();
    assert_eq!(values, ["auto", "default", "acceptEdits", "plan", "bypassPermissions"]);
}

/// A chat started with a versioned family name (`opus-5-5`, as a picker or
/// an agent's `--model` may pass it) failed every turn: Claude Code sent it to
/// the API unchanged ("There's an issue with the selected model (opus-5-5)").
/// The translator hands Claude Code the full id at spawn and on every switch.
#[tokio::test]
async fn versioned_family_names_reach_claude_code_as_full_ids() {
    assert_eq!(model_id("opus-5-5"), "claude-opus-5-5");
    assert_eq!(model_id("sonnet-5-5[1m]"), "claude-sonnet-5-5[1m]");
    // Leo, 2026-11-22: Claude Code refused `fable-5.2` (`unrecognized_model`).
    assert_eq!(model_id("fable-5.2"), "claude-fable-5-2");
    assert_eq!(model_id("Fable 5.2"), "claude-fable-5-2");
    assert_eq!(model_id("opus-5.5[1m]"), "claude-opus-5-5[1m]");
    for unchanged in ["opus", "opusplan", "opus[1m]", "claude-opus-5-5", "default", "gpt-6.1-sol"] {
        assert_eq!(model_id(unchanged), unchanged);
    }

    let profile: crate::config::HarnessProfile =
        serde_json::from_value(json!({"kind": "claude-stdio", "argv": ["claude"]})).unwrap();
    let plan = spawn_plan(&profile, None, false, None, None, "default", Some("opus-5-5"));
    let at = plan.args.iter().position(|a| a == "--model").expect("--model");
    assert_eq!(plan.args[at + 1], "claude-opus-5-5");

    let t = Translator::new("acp-1".into(), "default", "opus-5-5", "default");
    assert_eq!(*t.model.lock().await, "claude-opus-5-5");
    let req = Message::request(
        3,
        method::SESSION_SET_MODEL,
        json!({"sessionId": "acp-1", "modelId": "haiku-5-5"}),
    );
    let Outbound::Lines(lines) = t.outbound(&req).await else { panic!() };
    assert_eq!(lines[0]["request"]["model"], "claude-haiku-5-5");
    let req = Message::request(
        4,
        method::SESSION_SET_CONFIG_OPTION,
        json!({"sessionId": "acp-1", "configId": "model", "value": "sonnet-5-5"}),
    );
    let Outbound::Lines(lines) = t.outbound(&req).await else { panic!() };
    assert_eq!(lines[0]["request"]["model"], "claude-sonnet-5-5");
}

/// A Claude chat showed no thinking (Leo: "why is no thinking appearing for
/// you?"): Claude Code 2.1.310 in `-p` streams its thinking blocks empty
/// (display omitted) unless asked for summaries, so no `agent_thought_chunk`
/// ever went out. The chat asks for them; a profile that pins its own display
/// keeps it.
#[test]
fn claude_chats_ask_for_thinking_summaries() {
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(json!({"kind": "claude-stdio", "argv": ["claude"]})).unwrap();
    let plan = spawn_plan(&profile, None, false, None, None, "default", None);
    let at = plan.args.iter().position(|a| a == "--thinking-display").expect("--thinking-display");
    assert_eq!(plan.args[at + 1], "summarized");

    let pinned: crate::config::HarnessProfile = serde_json::from_value(
        json!({"kind": "claude-stdio", "argv": ["claude", "--thinking-display", "omitted"]}),
    )
    .unwrap();
    let plan = spawn_plan(&pinned, None, false, None, None, "default", None);
    assert_eq!(
        plan.args.iter().filter(|a| *a == "--thinking-display").count(),
        1,
        "{:?}",
        plan.args
    );
    assert!(plan.args.iter().any(|a| a == "omitted"));
}

/// Two chats in two folders shared no cached system prompt: Claude Code's per-machine sections
/// (cwd, env, memory paths, git status) sat inside it. Every chat moves them to its first user
/// message; a profile that passes the flag itself is not given a second copy.
#[test]
fn claude_chats_keep_per_machine_sections_out_of_the_cached_system_prompt() {
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(json!({"kind": "claude-stdio", "argv": ["claude"]})).unwrap();
    let plan = spawn_plan(&profile, None, false, None, None, "default", None);
    assert_eq!(
        plan.args.iter().filter(|a| *a == EXCLUDE_DYNAMIC_FLAG).count(),
        1,
        "{:?}",
        plan.args
    );
    let resumed = spawn_plan(&profile, Some("sid"), true, None, None, "default", None);
    assert!(resumed.args.iter().any(|a| a == EXCLUDE_DYNAMIC_FLAG), "{:?}", resumed.args);

    let pinned: crate::config::HarnessProfile = serde_json::from_value(
        json!({"kind": "claude-stdio", "argv": ["claude", EXCLUDE_DYNAMIC_FLAG]}),
    )
    .unwrap();
    let plan = spawn_plan(&pinned, None, false, None, None, "default", None);
    assert_eq!(
        plan.args.iter().filter(|a| *a == EXCLUDE_DYNAMIC_FLAG).count(),
        1,
        "{:?}",
        plan.args
    );
}

/// The mode the translator starts in is the mode the spawned Claude Code runs in: the one the
/// profile's argv pins (both spellings), else the chat's, with `bypassPermissions` moved to Claude
/// Code's own mode only when the process could not take it. `spawn_plan` puts that same mode on
/// the command line, and never a second `--permission-mode` over a pinned one.
#[test]
fn the_translator_starts_in_the_mode_the_process_runs_in() {
    let profile = |argv: Value| -> crate::config::HarnessProfile {
        serde_json::from_value(json!({"kind": "claude-stdio", "argv": argv})).unwrap()
    };
    let flag_values = |plan: &SpawnPlan| -> Vec<String> {
        plan.args
            .iter()
            .enumerate()
            .filter(|(_, a)| *a == "--permission-mode")
            .map(|(i, _)| plan.args[i + 1].clone())
            .collect()
    };

    for pinned in [
        profile(json!(["claude", "--permission-mode", "default"])),
        profile(json!(["claude", "--permission-mode=default"])),
    ] {
        for asked in ["auto", "bypassPermissions", "acceptEdits"] {
            assert_eq!(spawn_mode(&pinned, asked), "default", "{:?} asked {asked}", pinned.argv);
            let plan = spawn_plan(&pinned, None, false, Some("fresh"), None, asked, None);
            let named = plan.args.iter().filter(|a| a.starts_with("--permission-mode")).count();
            assert_eq!(named, 1, "only the profile's own mode: {:?}", plan.args);
        }
    }

    let open = profile(json!(["claude"]));
    for asked in ["auto", "default", "acceptEdits", "plan"] {
        assert_eq!(spawn_mode(&open, asked), asked);
        let plan = spawn_plan(&open, None, false, Some("fresh"), None, asked, None);
        assert_eq!(flag_values(&plan), [asked], "{:?}", plan.args);
    }
    let bypass = spawn_mode(&open, "bypassPermissions");
    let plan = spawn_plan(&open, None, false, Some("fresh"), None, "bypassPermissions", None);
    assert_eq!(flag_values(&plan), [bypass], "{:?}", plan.args);
    let expected = if bypass_allowed(&open) { "bypassPermissions" } else { OWN_MODE };
    assert_eq!(bypass, expected);

    // A profile passing a skip flag itself takes bypassPermissions as it is.
    let skips = profile(json!(["claude", "--dangerously-skip-permissions"]));
    assert_eq!(spawn_mode(&skips, "bypassPermissions"), "bypassPermissions");
}

/// Claude Code rejects the optional bypass capability at launch in restricted
/// mode, even when the profile pins normal permission mode.
#[test]
fn restricted_profiles_never_gain_an_automatic_bypass_capability() {
    for flag in ["--restricted", "--restricted=true"] {
        let profile: crate::config::HarnessProfile = serde_json::from_value(json!({
            "kind": "claude-stdio",
            "argv": ["claude", flag, "--permission-mode", "default"],
            "env": {"IS_SANDBOX": "1"}
        }))
        .unwrap();
        assert!(!bypass_allowed(&profile));
        for resume in [None, Some("existing")] {
            let plan = spawn_plan(&profile, resume, false, None, None, "default", None);
            assert!(plan.args.iter().any(|arg| arg == flag));
            assert!(!plan.args.iter().any(|arg| arg == ALLOW_BYPASS_FLAG));
            assert!(!plan.args.iter().any(|arg| arg == "--dangerously-skip-permissions"));
            assert_eq!(spawn_mode(&profile, "default"), "default");
        }
    }
}

/// A chat nothing chose a mode for (a pooled spare, a fresh cold start) on a profile that passes
/// `--dangerously-skip-permissions` starts in Bypass permissions: acpmux sets no start mode over
/// that pin, and spawned with `--permission-mode auto` a `claude-sr2` chat ran in Auto while the
/// composer named Bypass permissions. Any other profile starts in Claude Code's own Auto, and a
/// `--permission-mode` the argv pins still wins.
#[test]
fn an_unchosen_mode_is_the_profiles_skip_flag_else_claude_codes_own() {
    // A config folder with no settings.json: the runner's own ~/.claude never leaks in.
    let none = tempfile::tempdir().unwrap();
    let dir = none.path().to_str().unwrap().to_owned();
    let profile = |argv: Value| -> crate::config::HarnessProfile {
        serde_json::from_value(
            json!({"kind": "claude-stdio", "argv": argv, "env": {"CLAUDE_CONFIG_DIR": dir}}),
        )
        .unwrap()
    };
    let skips = profile(json!(["claude-sr2", "--dangerously-skip-permissions"]));
    assert_eq!(unchosen_mode(&skips), "bypassPermissions");
    let plan = spawn_plan(&skips, None, false, Some("fresh"), None, unchosen_mode(&skips), None);
    let at = plan.args.iter().position(|a| a == "--permission-mode").expect("a mode");
    assert_eq!(plan.args[at + 1], "bypassPermissions", "{:?}", plan.args);
    assert_eq!(spawn_mode(&skips, unchosen_mode(&skips)), "bypassPermissions");

    for open in [
        profile(json!(["claude"])),
        profile(json!(["claude", "--allow-dangerously-skip-permissions"])),
    ] {
        assert_eq!(unchosen_mode(&open), OWN_MODE, "{:?}", open.argv);
    }
    let pinned = profile(json!([
        "claude",
        "--dangerously-skip-permissions",
        "--permission-mode",
        "default"
    ]));
    assert_eq!(spawn_mode(&pinned, unchosen_mode(&pinned)), "default");
}

/// The person's saved Claude Code "Default permission mode" (`permissions.defaultMode`) is the
/// mode a chat acpmux sets no start mode for runs in, as `claude` in a terminal would: Harness
/// Default no longer runs Auto whatever they saved. The profile's skip flag still wins, and a value
/// Claude Code's menu does not list is Auto.
#[test]
fn an_unchosen_mode_is_the_persons_saved_claude_default_mode() {
    let home = tempfile::tempdir().unwrap();
    std::fs::write(
        home.path().join("settings.json"),
        r#"{"permissions": {"defaultMode": "acceptEdits", "allow": []}}"#,
    )
    .unwrap();
    let dir = home.path().to_str().unwrap().to_owned();
    let profile = |argv: Value| -> crate::config::HarnessProfile {
        serde_json::from_value(
            json!({"kind": "claude-stdio", "argv": argv, "env": {"CLAUDE_CONFIG_DIR": dir}}),
        )
        .unwrap()
    };
    assert_eq!(unchosen_mode(&profile(json!(["claude"]))), "acceptEdits");
    let plain = profile(json!(["claude"]));
    let plan = spawn_plan(&plain, None, false, Some("fresh"), None, unchosen_mode(&plain), None);
    let at = plan.args.iter().position(|a| a == "--permission-mode").expect("a mode");
    assert_eq!(plan.args[at + 1], "acceptEdits", "{:?}", plan.args);
    assert_eq!(
        unchosen_mode(&profile(json!(["claude", "--dangerously-skip-permissions"]))),
        "bypassPermissions"
    );
    for (saved, want) in [
        (Some("default"), "default"),
        (Some("plan"), "plan"),
        (Some("bypassPermissions"), "bypassPermissions"),
        (Some("dontAsk"), OWN_MODE),
        (Some(""), OWN_MODE),
        (None, OWN_MODE),
    ] {
        assert_eq!(unchosen_mode_given(&plain, saved), want, "{saved:?}");
    }
    assert_eq!(
        crate::harness_config::claude_saved_mode(r#"{"permissions":{"defaultMode":" plan "}}"#)
            .as_deref(),
        Some("plan")
    );
    assert_eq!(crate::harness_config::claude_saved_mode("not json"), None);
}

/// A Stop hook that blocks the stop: Claude Code writes its reason as a synthetic user line
/// (`Stop hook feedback:\n<reason>`). It becomes one `stop_hook_feedback` update with the reason;
/// a subagent's own, or a synthetic line with another head, is none.
#[tokio::test]
async fn a_stop_hook_block_is_one_update_with_its_reason() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let kinds = |msgs: &[Message]| -> Vec<Value> {
        msgs.iter()
            .filter_map(|m| match m {
                Message::Notification { params, .. } => {
                    params.as_ref().and_then(|p| p.get("update")).cloned()
                }
                _ => None,
            })
            .collect()
    };
    let hook = json!({"type": "user", "session_id": "s", "parent_tool_use_id": null, "isSynthetic": true,
        "message": {"role": "user", "content": [{"type": "text", "text": "Stop hook feedback:\n[~/.claude/hooks/check.sh]: 2 tests still fail."}]}});
    let updates = kinds(&t.inbound(&hook).await);
    assert_eq!(
        updates,
        [
            json!({"sessionUpdate": "stop_hook_feedback", "text": "[~/.claude/hooks/check.sh]: 2 tests still fail."})
        ]
    );
    let mut child = hook.clone();
    child["parent_tool_use_id"] = json!("toolu_1");
    assert!(
        !kinds(&t.inbound(&child).await).iter().any(|u| u["sessionUpdate"] == "stop_hook_feedback"),
        "a subagent's hook is its own"
    );
    let other = json!({"type": "user", "session_id": "s", "parent_tool_use_id": null, "isSynthetic": true,
        "message": {"role": "user", "content": "hook text"}});
    assert!(kinds(&t.inbound(&other).await).is_empty());
}

/// A pooled Claude Code is warmed with one side question while idle (`WARM`, `hub/pool/start.rs`):
/// a `side_question` control request whose answer is the request's, never a prompt or a
/// transcript event; a warm asked while a turn runs is refused before writing anything.
#[tokio::test]
async fn a_warm_is_one_idle_side_question_and_refused_in_a_turn() {
    let t = Translator::new("acp-1".into(), "default", "haiku", "default");
    let req = Message::request(30, WARM, json!({}));
    let Outbound::Lines(lines) = t.outbound(&req).await else { panic!("an idle warm writes") };
    assert_eq!(
        lines,
        vec![json!({
            "type": "control_request",
            "request_id": "side-30",
            "request": {"subtype": "side_question", "question": WARM_QUESTION},
        })]
    );
    let msgs = t
        .inbound(&json!({
            "type": "control_response",
            "response": {"subtype": "success", "request_id": "side-30",
                         "response": {"response": "ok", "synthetic": false}}
        }))
        .await;
    assert!(
        matches!(&msgs[..], [Message::Response { id, result: Some(_), error: None }] if *id == 30),
        "{msgs:?}"
    );
    t.in_turn.store(true, Ordering::SeqCst);
    let busy = Message::request(31, WARM, json!({}));
    assert!(matches!(
        t.outbound(&busy).await,
        Outbound::Reply(Message::Response { error: Some(_), .. })
    ));
}

/// Claude Code's `init` names the release it runs without the `[1m]` the chat asked for
/// (`claude-fable-5-2` for `claude-fable-5-2[1m]`): the session keeps its 1M window, so its
/// model option names the model the chat and the picker's live list name.
#[tokio::test]
async fn init_keeps_the_one_million_window_the_session_asked_for() {
    assert_eq!(init_model("claude-fable-5-2[1m]", "claude-fable-5-2"), "claude-fable-5-2[1m]");
    assert_eq!(
        init_model("claude-fable-5-2[1m]", "claude-fable-5-2-20261109"),
        "claude-fable-5-2-20261109[1m]"
    );
    assert_eq!(init_model("opus[1m]", "claude-opus-5-5"), "claude-opus-5-5[1m]");
    assert_eq!(init_model("opus[1m]", "claude-opus-5-5[1m]"), "claude-opus-5-5[1m]");
    assert_eq!(init_model("claude-fable-5-2[1m]", "claude-haiku-5-5"), "claude-haiku-5-5");
    assert_eq!(init_model("opus", "claude-opus-5-5"), "claude-opus-5-5");
    assert_eq!(init_model("claude-sonnet-5-5", "claude-sonnet-5-5"), "claude-sonnet-5-5");

    let t = Translator::new("acp-1".into(), "default", "claude-fable-5-2[1m]", "default");
    let _ = t
        .inbound(&json!({"type": "system", "subtype": "init", "session_id": "claude-1",
            "model": "claude-fable-5-2"}))
        .await;
    assert_eq!(*t.model.lock().await, "claude-fable-5-2[1m]");
    let options = t.config_options_value().await;
    assert_eq!(options[0]["currentValue"], "claude-fable-5-2[1m]");
}
