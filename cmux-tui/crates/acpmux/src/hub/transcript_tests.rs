//! `TranscriptBuilder`: what a fresh agent session reads of a chat (a fork onto another harness,
//! a fork of an agent without `session/fork`, a refused resume). Every message the chat shows is
//! in it, word for word or, past the budget, by its opening words under a line that says so; the
//! first prompt is never lost (#50094: a pi chat forked onto Claude lost its codeword).

use super::*;

enum Event<'a> {
    User(&'a str),
    Agent(&'a str),
    Summary(&'a str),
}

fn build(events: &[Event<'_>], max_chars: usize) -> Option<String> {
    let mut builder = TranscriptBuilder::new(max_chars);
    for event in events {
        match event {
            Event::User(text) => builder.user(Some(text)),
            Event::Agent(text) => builder.agent_chunk(text),
            Event::Summary(text) => builder.compaction_summary(text),
        }
    }
    builder.finish()
}

#[test]
fn a_chat_that_fits_is_carried_word_for_word() {
    assert_eq!(build(&[], 100), None);
    let text = build(
        &[Event::User("hello"), Event::Agent("  a "), Event::Agent("b  "), Event::User("next")],
        1000,
    );
    assert_eq!(text.as_deref(), Some("user: hello\n\nassistant: a b\n\nuser: next"));
    assert_eq!(build(&[Event::Agent("answer")], 100).as_deref(), Some("assistant: answer"));
}

/// A chat far over the budget: its first prompt (the codeword) and its newest turns are word
/// for word, every message between is there by its opening words, and a line says which.
#[test]
fn a_long_chat_keeps_its_first_prompt_and_says_what_it_shortened() {
    let essay = "word ".repeat(2_000);
    let mut events = vec![Event::User("Remember codeword PELICAN-41."), Event::Agent("noted")];
    let prompts: Vec<String> = (0..40).map(|i| format!("question {i}: {essay}")).collect();
    for p in &prompts {
        events.push(Event::User(p));
        events.push(Event::Agent(&essay));
    }
    events.push(Event::User("LAST-PROMPT"));
    events.push(Event::Agent("LAST-REPLY"));
    let max = 60_000;
    let text = build(&events, max).unwrap();
    assert!(text.starts_with("user: Remember codeword PELICAN-41."), "{}", &text[..200]);
    assert!(text.ends_with("user: LAST-PROMPT\n\nassistant: LAST-REPLY"));
    assert!(text.contains("[acpmux shortened messages 2 to "), "{}", &text[..600]);
    assert!(text.contains("the chat itself still shows them in full"));
    // Every question the chat shows is there, by its opening words at least.
    for i in 0..40 {
        assert!(text.contains(&format!("user: question {i}: word word")), "question {i}");
    }
    assert!(text.chars().count() <= max + 400, "{}", text.chars().count());
}

/// After a compaction the summary stands for what came before it, but the first prompt stays.
#[test]
fn a_compacted_chat_keeps_its_first_prompt_and_the_summary() {
    let text = build(
        &[
            Event::User("FIRST"),
            Event::Agent("ignored"),
            Event::User("before"),
            Event::Summary("SUMMARY"),
            Event::User("after"),
            Event::Agent("  answer  "),
        ],
        1000,
    )
    .unwrap();
    assert_eq!(
        text,
        "user: FIRST\n\n<compaction_summary>\nSUMMARY\n</compaction_summary>\n\nuser: after\n\nassistant: answer"
    );
}

/// One message over the whole budget keeps its end, and says how much was cut.
#[test]
fn one_huge_reply_keeps_its_end() {
    let huge = format!("{}THE-END", "x".repeat(10_000));
    let text = build(&[Event::User("q"), Event::Agent(&huge)], 1_000).unwrap();
    assert!(text.starts_with("user: q"), "{text}");
    assert!(text.ends_with("THE-END"), "{text}");
    assert!(text.contains("omitted"), "{text}");
    assert!(text.chars().count() < 1_200, "{}", text.chars().count());
}

/// However long the log, the builder holds about its budget.
#[test]
fn the_builder_holds_its_budget_however_long_the_log() {
    let mut builder = TranscriptBuilder::new(10_000);
    let line = "y".repeat(500);
    for i in 0..20_000 {
        builder.user(Some(&format!("{i} {line}")));
        builder.agent_chunk(&line);
    }
    assert!(builder.recent_chars <= 10_000 + 600, "{}", builder.recent_chars);
    assert!(builder.shortened_chars <= 10_000 / 4, "{}", builder.shortened_chars);
    let text = builder.finish().unwrap();
    assert!(text.contains("are left out entirely"), "{}", &text[..400]);
    assert!(text.starts_with("user: 0 "));
}

/// Tool calls and updates build a deterministic, prefix-stable `<workspace_state>` block carrying
/// relativized modified/read file paths and recent/failed commands, surviving compaction for
/// modified files while excluding subagent calls and tool-results spill files.
#[test]
fn workspace_state_captures_files_and_commands_deterministically() {
    let rec = |seq: u64, kind: &str, msg: Value| EventRecord {
        seq,
        at: seq,
        dir: "agent".into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    };
    let records = vec![
        EventRecord {
            seq: 1,
            at: 1,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "Fix the cache bug"}),
            host_seq: None,
        },
        // Read file A (Claude style)
        rec(
            2,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "t1",
                "kind": "read",
                "_meta": {"claude": {"tool": "Read"}, "acpmux": {"canonicalPath": "/repo/src/a.rs"}},
                "rawInput": {"file_path": "/repo/src/a.rs"}
            }}}),
        ),
        // Read internal tool-results spill file (must be ignored)
        rec(
            3,
            "tool_call_update",
            json!({"params": {"update": {
                "toolCallId": "t2",
                "kind": "read",
                "_meta": {"claude": {"tool": "Read"}, "acpmux": {"canonicalPath": "/home/.claude/projects/x/tool-results/abc.txt"}},
                "rawInput": {"file_path": "/home/.claude/projects/x/tool-results/abc.txt"}
            }}}),
        ),
        // Edit file A (promotes out of files_read into files_modified)
        rec(
            4,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "t3",
                "kind": "edit",
                "_meta": {"claude": {"tool": "Edit"}, "acpmux": {"canonicalPath": "/repo/src/a.rs"}},
                "rawInput": {"file_path": "/repo/src/a.rs"}
            }}}),
        ),
        // Subagent edit (must be ignored)
        rec(
            5,
            "tool_call",
            json!({"params": {
                "_meta": {"acpmux": {"subagent": "sub-1"}},
                "update": {
                    "toolCallId": "t4",
                    "kind": "edit",
                    "rawInput": {"file_path": "/repo/src/subagent_only.rs"}
                }
            }}),
        ),
        // Compaction clears pre-compaction reads/commands, keeps files_modified!
        rec(
            6,
            "compaction_summary",
            json!({"params": {"update": {"text": "Earlier work summary"}}}),
        ),
        // Post-compaction read (Antigravity/Codex style)
        rec(
            7,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "t5",
                "name": "read_file",
                "args": {"Path": "/repo/src/b.rs"}
            }}}),
        ),
        // Post-compaction shell command + failed update
        rec(
            8,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "t6",
                "kind": "execute",
                "args": {"CommandLine": "cargo test -p acpmux --lib transcript"}
            }}}),
        ),
        rec(
            9,
            "tool_call_update",
            json!({"params": {"update": {
                "toolCallId": "t6",
                "status": "failed"
            }}}),
        ),
    ];

    let run = || {
        let mut b = TranscriptBuilder::with_cwd(20_000, Some(std::path::PathBuf::from("/repo")));
        for r in &records {
            b.read(r);
        }
        b.finish().unwrap()
    };
    let first_out = run();
    let second_out = run();
    // 100% deterministic prefix stability across repeated builds.
    assert_eq!(first_out, second_out);
    assert!(first_out.starts_with("user: Fix the cache bug\n\n<workspace_state>\n"), "{first_out}");
    assert!(first_out.contains("files_modified:\n- src/a.rs\n"), "{first_out}");
    assert!(first_out.contains("files_read:\n- src/b.rs\n"), "{first_out}");
    assert!(!first_out.contains("tool-results"), "{first_out}");
    assert!(!first_out.contains("subagent_only.rs"), "{first_out}");
    assert!(
        first_out.contains("failed_commands:\n- cargo test -p acpmux --lib transcript\n"),
        "{first_out}"
    );
    assert!(first_out.contains("</workspace_state>\n\n<compaction_summary>"), "{first_out}");
}

#[test]
fn quota_spam_is_collapsed_without_touching_normal_replies() {
    let spam = "Done editing src/lib.rs.\n\n\
        ⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 26m26s.\n\n\
        ⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 26m01s.\n\n\
        ⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 25m56s.";
    let collapsed = collapse_quota_spam(spam);
    assert!(collapsed.contains("Done editing src/lib.rs."), "{collapsed}");
    assert!(collapsed.contains("Resets in 26m26s."), "{collapsed}");
    assert!(collapsed.contains("[… 2 repeated quota notices collapsed …]"), "{collapsed}");
    assert!(!collapsed.contains("Resets in 25m56s."), "{collapsed}");

    let normal = "fn main() {\n    println!(\"hello\");\n}";
    assert_eq!(collapse_quota_spam(normal), normal);

    // Code fences and quoted string literals containing quota text must never be collapsed.
    let code_example = "```rust\n\
        let a = \"Individual quota reached. Resets in 10m.\";\n\
        let b = \"Individual quota reached. Resets in 5m.\";\n\
        ```";
    assert_eq!(collapse_quota_spam(code_example), code_example);

    let quoted_prose = "Example 1: \"Individual quota reached. Resets in 10m.\"\n\
        Example 2: \"Individual quota reached. Resets in 5m.\"";
    assert_eq!(collapse_quota_spam(quoted_prose), quoted_prose);
}

#[test]
fn workspace_state_and_streaming_quota_filter_handle_edge_cases() {
    let rec = |seq: u64, kind: &str, msg: Value| EventRecord {
        seq,
        at: seq,
        dir: "agent".into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    };
    let mut records = vec![
        EventRecord {
            seq: 1,
            at: 1,
            dir: "mux".into(),
            kind: "user_message".into(),
            msg: json!({"text": "Run checks"}),
            host_seq: None,
        },
        // 1. In-progress edit that later fails must NOT appear in files_modified.
        rec(
            2,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "e-fail",
                "kind": "edit",
                "status": "in_progress",
                "rawInput": {"file_path": "/repo/src/refused.rs"}
            }}}),
        ),
        rec(
            3,
            "tool_call_update",
            json!({"params": {"update": {
                "toolCallId": "e-fail",
                "status": "failed"
            }}}),
        ),
        // 2. In-progress edit that completes in a later update DOES appear in files_modified.
        rec(
            4,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "e-ok",
                "kind": "edit",
                "status": "in_progress",
                "_meta": {"acpmux": {"canonicalPath": "/repo/src/notes.txt"}},
                "rawInput": {"file_path": "./notes.txt"}
            }}}),
        ),
        rec(
            5,
            "tool_call_update",
            json!({"params": {"update": {
                "toolCallId": "e-ok",
                "status": "completed"
            }}}),
        ),
        // 3. OpenCode command keeps status=completed with nonzero rawOutput.exit_code.
        rec(
            6,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": "cmd-oc",
                "kind": "execute",
                "status": "in_progress",
                "rawInput": {"command": "cargo clippy --workspace"}
            }}}),
        ),
        rec(
            7,
            "tool_call_update",
            json!({"params": {"update": {
                "toolCallId": "cmd-oc",
                "status": "completed",
                "rawOutput": {"exit_code": 101}
            }}}),
        ),
    ];

    // 4. Read 20 files, then edit them all to free read slots, then read file 20.
    let mut seq = 8u64;
    for i in 0..20 {
        records.push(rec(
            seq,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": format!("r{i}"),
                "kind": "read",
                "status": "completed",
                "_meta": {"acpmux": {"canonicalPath": format!("/repo/src/r{i}.rs")}},
                "rawInput": {"file_path": format!("./src/r{i}.rs")}
            }}}),
        ));
        seq += 1;
        records.push(rec(
            seq,
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": format!("w{i}"),
                "kind": "edit",
                "status": "completed",
                "_meta": {"acpmux": {"canonicalPath": format!("/repo/src/r{i}.rs")}},
                "rawInput": {"file_path": format!("./src/r{i}.rs")}
            }}}),
        ));
        seq += 1;
    }
    records.push(rec(
        seq,
        "tool_call",
        json!({"params": {"update": {
            "toolCallId": "r-after",
            "kind": "read",
            "status": "completed",
            "rawInput": {"file_path": "/repo/src/after_edits.rs"}
        }}}),
    ));
    seq += 1;

    // 5. Real assistant answer followed by more quota spam than max_chars must retain the answer.
    records.push(rec(
        seq,
        "agent_message_chunk",
        json!({"params": {"update": {"content": {"text": "Root cause fixed in src/notes.txt.\n\n"}}}}),
    ));
    seq += 1;
    for i in 0..120 {
        records.push(rec(
            seq,
            "agent_message_chunk",
            json!({"params": {"update": {"content": {"text": format!(
                "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in {i}m.\n\n"
            )}}}}),
        ));
        seq += 1;
    }

    let mut b = TranscriptBuilder::with_cwd(4_000, Some(std::path::PathBuf::from("/repo")));
    for r in &records {
        b.read(r);
    }
    let out = b.finish().unwrap();
    assert!(!out.contains("src/refused.rs"), "failed edit leaked: {out}");
    assert!(out.contains("- src/notes.txt"), "completed pending edit missing: {out}");
    assert!(!out.contains("./notes.txt"), "alias leaked alongside canonicalPath: {out}");
    assert!(
        out.contains("failed_commands:\n- cargo clippy --workspace\n"),
        "nonzero exit_code missed: {out}"
    );
    assert!(
        out.contains("files_read:\n- src/after_edits.rs\n"),
        "read slot not freed after promotion to modified: {out}"
    );
    assert!(
        out.contains("Root cause fixed in src/notes.txt."),
        "quota spam evicted real answer: {out}"
    );
    assert!(out.contains("[… 119 repeated quota notices collapsed …]"), "{out}");
}

#[tokio::test]
async fn hub_transcript_includes_workspace_state_within_budget() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    let store = crate::store::open(&cfg.store, dir.path()).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "baton", "name": "baton",
        "harness": "claude", "cwd": "/work/cmux", "status": "idle", "turnCount": 1,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let session = hub.resolve("baton").unwrap();

    hub.append(
        &session,
        "mux",
        "user_message",
        json!({"text": "Refactor baton", "promptId": "p1"}),
    );
    for i in 0..80 {
        hub.append(
            &session,
            "agent",
            "tool_call",
            json!({"params": {"update": {
                "toolCallId": format!("w{i}"),
                "kind": "edit",
                "_meta": {"acpmux": {"canonicalPath": format!("/work/cmux/src/file_{i}.rs")}}
            }}}),
        );
    }
    hub.append(
        &session,
        "agent",
        "agent_message_chunk",
        json!({"params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Finished refactoring."}}}}),
    );
    assert!(hub.store.wait_durable(std::time::Duration::from_secs(20)).unwrap());

    let out = hub.transcript(&session, 4_000, "p_next").unwrap();
    assert!(out.contains("<workspace_state>"), "{out}");
    assert!(out.contains("- src/file_0.rs"), "{out}");
    assert!(out.contains("assistant: Finished refactoring."), "{out}");
    assert!(out.chars().count() <= 4_100, "len={}", out.chars().count());
}

/// [`Hub::missed_turns`] reads the copies of its kinds past the mark only; what it tells is
/// what a scan of the whole log past the mark, keeping its kinds, told, for every mark, on
/// a log on disk of many segments with tool updates and the mux's records between.
#[tokio::test]
async fn the_missed_turns_read_past_the_mark_tell_what_the_whole_scan_did() {
    let dir = tempfile::tempdir().unwrap();
    let mut cfg = crate::config::Config::default();
    cfg.store.mode = crate::config::StoreMode::Local;
    cfg.store.segment_bytes = 64 * 1024;
    let store = crate::store::open(&cfg.store, dir.path()).unwrap();
    let meta = json!({"schema": crate::store::META_SCHEMA, "id": "behind", "name": "behind",
        "harness": "claude", "cwd": "/tmp", "status": "idle", "turnCount": 3,
        "createdAt": 1, "updatedAt": 2});
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    let hub = Hub::new(cfg, store);
    hub.begin_startup(false);
    let session = hub.resolve("behind").unwrap();
    let chunk = |text: String| {
        json!({"params": {"update": {"sessionUpdate": "agent_message_chunk",
                                     "content": {"type": "text", "text": text}}}})
    };
    for n in 0..240 {
        hub.append(&session, "mux", "user_message", json!({"text": format!("ask {n}")}));
        hub.append(
            &session,
            "agent",
            "tool_call_update",
            json!({"params": {"n": n, "pad": "x".repeat(800)}}),
        );
        hub.append(&session, "agent", "agent_message_chunk", chunk(format!("reply {n} ")));
        hub.append(&session, "mux", "turn_result", json!({"turnSeq": n}));
        if n == 60 {
            let summary = json!({"params": {"update": {"text": "the first sixty"}}});
            hub.append(&session, "agent", "compaction_summary", summary);
        }
    }
    assert!(hub.store.wait_durable(std::time::Duration::from_secs(20)).unwrap());
    let end = session.seq.load(std::sync::atomic::Ordering::SeqCst);
    for after in [1, 2, 3, 17, 200, 243, 244, 300, end / 2, end - 5, end - 1, end] {
        for max_chars in [40, REPLAY_CHARS] {
            let mut want = TranscriptBuilder::new(max_chars);
            hub.store
                .scan(&session.id, after, &mut |e| {
                    if KINDS.contains(&e.kind.as_str()) {
                        want.read(&e);
                    }
                    true
                })
                .unwrap();
            let want = want.finish().map(|text| {
                json!({"type": "text", "text": format!("<restored_transcript note=\"acpmux restored the turns this agent session did not see (it resumed from an older copy of itself); tool state was not restored\">\n{text}\n</restored_transcript>\n")})
            });
            session.meta.lock().unwrap().agent_behind_seq = Some(after);
            assert_eq!(hub.missed_turns(&session, max_chars), want, "past {after}, {max_chars}");
        }
    }
}
