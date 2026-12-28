//! Regression tests for retroactive rescue of bloated Antigravity `subagent_progress` journals
//! and filtering of ignored Antigravity child-scoped bare tool updates on parent transcript pages.

use super::*;
use crate::store::{EventRecord, SessionMeta, Store};

const OPEN_LIMIT: usize = 400;
const OPEN_BYTES: usize = 128 * 1024;

fn hub(store: Box<dyn Store>) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg, store)
}

fn meta(id: &str) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "agy chat", "harness": "antigravity",
        "cwd": "/tmp", "status": "running", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap()
}

fn transcript(omit: bool) -> EventFilter {
    EventFilter::parse(Some(&json!(["transcript"]))).unwrap().omitting_superseded(omit)
}

fn prompt(seq: u64, text: &str) -> EventRecord {
    EventRecord {
        seq,
        at: seq,
        dir: "mux".into(),
        kind: "user_message".into(),
        msg: json!({"text": text}),
        host_seq: None,
    }
}

fn agent(seq: u64, kind: &str, update: Value) -> EventRecord {
    let msg = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {"sessionId": "a", "update": update}
    });
    EventRecord { seq, at: seq, dir: "in".into(), kind: kind.into(), msg, host_seq: None }
}

fn chunk(seq: u64, id: &str, text: &str) -> EventRecord {
    agent(
        seq,
        "agent_message_chunk",
        json!({"sessionUpdate": "agent_message_chunk", "messageId": id, "content": {"type": "text", "text": text}}),
    )
}

/// Retroactive rescue of a legacy bloated AGY journal: repeated cumulative `subagent_progress`
/// records (with duplicated `parentMessages`) and AGY child-scoped bare tool updates must not
/// crowd out visible parent transcript rows on a byte-bounded parent page, while preserving every
/// unique `parentMessages` ID, Claude/Codex child tool records, nested AGY lifecycle records, and
/// explicit per-subagent log reads.
#[test]
fn legacy_bloated_subagent_progress_and_agy_child_tools_do_not_crowd_out_parent_pages() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("c")).unwrap();

    let child_uuid = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
    let pad = "x".repeat(4000);
    let mut seq = 0u64;
    let mut next = || {
        seq += 1;
        seq
    };

    // Parent turn 1 (older)
    hub.store.append("c", &prompt(next(), "parent prompt 1")).unwrap();
    hub.store.append("c", &chunk(next(), "m1", "parent reply 1")).unwrap();

    // 40 legacy bloated subagent_progress ticks carrying cumulative parentMessages in BOTH
    // params.update and params._meta.acpmux.subagents[0], interleaved with 40 AGY child bare tool calls.
    let mut cumulative = Vec::new();
    let mut raw_bloat_bytes = 0usize;
    for tick in 0..40usize {
        if tick == 0 || tick == 20 {
            cumulative.push(json!({
                "id": format!("sub_agy:{tick}"),
                "at": 1000 + tick as u64,
                "text": format!("report {tick} {pad}")
            }));
        }
        let mut rec = agent(
            next(),
            "subagent_progress",
            json!({
                "sessionUpdate": "subagent_progress",
                "subagentSessionId": "sub_agy",
                "agentId": child_uuid,
                "tokens": (tick as u64 + 1) * 100,
                "toolUses": tick as u64 + 1,
                "elapsedMs": (tick as u64 + 1) * 1000,
                "action": format!("step {tick}"),
                "model": "gemini-3",
                "parentMessages": cumulative,
            }),
        );
        rec.msg["params"]["_meta"] = json!({
            "acpmux": {
                "subagents": [{
                    "id": "sub_agy",
                    "state": "running",
                    "agentId": child_uuid,
                    "background": true,
                    "startedAt": 1000,
                    "tokens": (tick as u64 + 1) * 100,
                    "toolUses": tick as u64 + 1,
                    "elapsedMs": (tick as u64 + 1) * 1000,
                    "action": format!("step {tick}"),
                    "model": "gemini-3",
                    "parentMessages": cumulative,
                }]
            }
        });
        raw_bloat_bytes += serde_json::to_vec(&rec.msg).unwrap().len();
        hub.store.append("c", &rec).unwrap();

        let mut child_tool = agent(
            next(),
            "tool_call",
            json!({
                "sessionUpdate": "tool_call",
                "toolCallId": format!("{child_uuid}:call_{tick}"),
                "title": format!("child cmd {tick}"),
                "rawOutput": pad,
            }),
        );
        child_tool.msg["params"]["_meta"] = json!({"acpmux": {"subagent": "sub_agy"}});
        raw_bloat_bytes += serde_json::to_vec(&child_tool.msg).unwrap().len();
        hub.store.append("c", &child_tool).unwrap();
    }

    // Claude/Codex child tool call (non-UUID toolCallId): MUST stay on parent transcript pages.
    let mut claude_child = agent(
        next(),
        "tool_call",
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": "toolu_01ABC",
            "title": "Read file",
        }),
    );
    claude_child.msg["params"]["_meta"] = json!({"acpmux": {"subagent": "sub_claude"}});
    let claude_seq = claude_child.seq;
    hub.store.append("c", &claude_child).unwrap();

    // Nested AGY lifecycle tool call (carries _meta.acpmux.subagents): MUST stay on parent pages.
    let mut nested_spawn = agent(
        next(),
        "tool_call",
        json!({
            "sessionUpdate": "tool_call",
            "toolCallId": format!("{child_uuid}:invoke_nested"),
            "name": "invoke_subagent",
        }),
    );
    nested_spawn.msg["params"]["_meta"] = json!({
        "acpmux": {
            "subagent": "sub_agy",
            "subagents": [{"id": "nested_1", "parent": "sub_agy", "state": "running"}]
        }
    });
    let nested_seq = nested_spawn.seq;
    hub.store.append("c", &nested_spawn).unwrap();

    // Parent turn 2 (newest)
    hub.store.append("c", &prompt(next(), "parent prompt 2")).unwrap();
    hub.store.append("c", &chunk(next(), "m2", "parent reply 2")).unwrap();

    let page = hub
        .events_page("c", 0, Some(u64::MAX), OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
        .unwrap();
    let rescued_bytes: usize =
        page.events.iter().map(|r| serde_json::to_vec(&r.msg).unwrap().len()).sum();
    println!(
        "agy-retroactive-rescue raw_bloat_bytes={raw_bloat_bytes} rescued_page_bytes={rescued_bytes} rescued_events={} has_more={}",
        page.events.len(),
        page.has_more
    );

    assert!(!page.has_more, "rescued page must fit all parent turns in one 128 KiB page");
    let kinds: Vec<&str> = page.events.iter().map(|r| r.kind.as_str()).collect();
    assert_eq!(
        kinds.iter().filter(|&&k| k == "user_message").count(),
        2,
        "both parent turns must be visible in the page: {kinds:?}"
    );
    let progress_records: Vec<&EventRecord> =
        page.events.iter().filter(|r| r.kind == "subagent_progress").collect();
    assert_eq!(
        progress_records.len(),
        1,
        "only the newest non-redundant subagent_progress should survive: {}",
        progress_records.len()
    );
    assert!(
        progress_records[0].msg.pointer("/params/update/parentMessages").is_none(),
        "duplicate params.update.parentMessages should be stripped"
    );
    let kept_ids: Vec<&str> = progress_records[0]
        .msg
        .pointer("/params/_meta/acpmux/subagents/0/parentMessages")
        .and_then(Value::as_array)
        .unwrap()
        .iter()
        .filter_map(|m| m.get("id").and_then(Value::as_str))
        .collect();
    assert_eq!(kept_ids, vec!["sub_agy:0", "sub_agy:20"], "zero parentMessages lost");
    assert!(
        page.events.iter().any(|r| r.seq == claude_seq),
        "Claude/Codex child tool call must stay on parent transcript pages"
    );
    assert!(
        page.events.iter().any(|r| r.seq == nested_seq),
        "nested AGY lifecycle record with _meta.acpmux.subagents must stay on parent pages"
    );
    assert!(
        !page.events.iter().any(|r| {
            r.kind == "tool_call"
                && r.msg
                    .pointer("/params/update/toolCallId")
                    .and_then(Value::as_str)
                    .is_some_and(|id| id.starts_with(&format!("{child_uuid}:call_")))
        }),
        "ignored AGY child bare tool calls must not leak into parent transcript pages"
    );

    // Explicit subagent read STILL sees the AGY child's own tool calls.
    let sub_page = hub
        .events_page(
            "c",
            0,
            Some(u64::MAX),
            OPEN_LIMIT,
            Some(OPEN_BYTES),
            true,
            &transcript(true).of_subagent(Some("sub_agy")),
        )
        .unwrap();
    assert!(
        sub_page.events.iter().any(|r| {
            r.msg
                .pointer("/params/update/toolCallId")
                .and_then(Value::as_str)
                .is_some_and(|id| id.starts_with(&format!("{child_uuid}:call_")))
        }),
        "explicit subagent page must still return the child's own tool calls"
    );
}

/// Bloated full-access `permission_auto` records (e.g. Antigravity repeating large tool inputs
/// across `args`, `rawInput`, and `content`) must not crowd out earlier turns from byte-bounded
/// transcript pages, while plan-approval `permission_auto` records and unbounded reads stay intact.
#[test]
fn bloated_permission_auto_records_do_not_crowd_out_parent_pages() {
    let hub = hub(Box::new(crate::store::MemoryStore::default()));
    hub.store.save(&meta("p")).unwrap();

    let mut seq = 0u64;
    let mut next = || {
        seq += 1;
        seq
    };
    let big = "z".repeat(16_000);

    // Earlier conversation turn that would be evicted by 10x 48 KB permission_auto records.
    hub.store.append("p", &prompt(next(), "earlier prompt")).unwrap();
    hub.store.append("p", &chunk(next(), "m-old", "earlier reply")).unwrap();

    for i in 0..10usize {
        hub.store
            .append(
                "p",
                &EventRecord {
                    seq: next(),
                    at: i as u64 + 10,
                    dir: "mux".into(),
                    kind: "permission_auto".into(),
                    msg: json!({
                        "permissionId": format!("perm-{i}"),
                        "fullAccess": "full_access",
                        "optionId": "allow_once",
                        "policy": "allow",
                        "request": {
                            "sessionId": "a",
                            "options": [{"optionId": "allow_once", "name": "Allow", "kind": "allow_once"}],
                            "toolCall": {
                                "toolCallId": format!("tc-{i}"),
                                "title": format!("Run command {i}"),
                                "kind": "execute",
                                "name": "run_command",
                                "status": "pending",
                                "locations": [{"path": "/tmp/a.rs"}],
                                "args": {"cmd": big},
                                "rawInput": {"cmd": big},
                                "content": [{"type": "text", "text": big}],
                                "rawOutput": big,
                            }
                        }
                    }),
                    host_seq: None,
                },
            )
            .unwrap();
    }

    // Plan approval permission_auto must preserve its plan payload intact.
    let plan_seq = next();
    hub.store
        .append(
            "p",
            &EventRecord {
                seq: plan_seq,
                at: 99,
                dir: "mux".into(),
                kind: "permission_auto".into(),
                msg: json!({
                    "permissionId": "perm-plan",
                    "fullAccess": "full_access",
                    "optionId": "allow_once",
                    "request": {
                        "sessionId": "a",
                        "options": [{"optionId": "allow_once", "name": "Allow", "kind": "allow_once"}],
                        "toolCall": {
                            "toolCallId": "tc-plan",
                            "title": "Approve plan",
                            "kind": "switch_mode",
                            "rawInput": {"plan": "# Plan\n1. Ship fix"},
                            "content": [{"type": "content", "content": {"type": "text", "text": "# Plan"}}],
                        }
                    }
                }),
                host_seq: None,
            },
        )
        .unwrap();

    // Byte-bounded transcript page with omit_superseded=true keeps the earlier turn and metadata.
    let page = hub
        .events_page("p", 0, Some(u64::MAX), OPEN_LIMIT, Some(OPEN_BYTES), true, &transcript(true))
        .unwrap();
    assert!(
        page.events.iter().any(|r| r.kind == "agent_message_chunk"
            && r.msg.pointer("/params/update/content/text").and_then(Value::as_str)
                == Some("earlier reply")),
        "bloated permission_auto records must not crowd out earlier replies"
    );
    let regular = page
        .events
        .iter()
        .find(|r| r.kind == "permission_auto" && r.msg["permissionId"] == "perm-0")
        .expect("compacted permission_auto record remains on page");
    assert_eq!(
        regular.msg.pointer("/request/toolCall/title").and_then(Value::as_str),
        Some("Run command 0")
    );
    assert_eq!(
        regular.msg.pointer("/request/toolCall/toolCallId").and_then(Value::as_str),
        Some("tc-0")
    );
    assert!(regular.msg.pointer("/request/toolCall/rawInput").is_none());
    assert!(regular.msg.pointer("/request/toolCall/args").is_none());
    assert!(regular.msg.pointer("/request/toolCall/content").is_none());
    assert!(regular.msg.pointer("/request/toolCall/rawOutput").is_none());

    let plan =
        page.events.iter().find(|r| r.seq == plan_seq).expect("plan permission_auto stays on page");
    assert_eq!(
        plan.msg.pointer("/request/toolCall/rawInput/plan").and_then(Value::as_str),
        Some("# Plan\n1. Ship fix")
    );

    // Non-superseded (audit/unbounded) reads keep full rawInput untouched.
    let raw = hub
        .events_page("p", 0, Some(u64::MAX), OPEN_LIMIT, None, true, &transcript(false))
        .unwrap();
    let raw_regular = raw
        .events
        .iter()
        .find(|r| r.kind == "permission_auto" && r.msg["permissionId"] == "perm-0")
        .unwrap();
    assert!(raw_regular.msg.pointer("/request/toolCall/rawInput").is_some());
}

/// Parent transcript pages on LocalStore must skip both Antigravity child bare tool updates and
/// incoming `session/request_permission` lines BEFORE JSON parsing (0 parsed lines for skipped records).
#[test]
fn parent_transcript_scan_skips_agy_child_tools_and_request_permission_unparsed() {
    let dir = std::env::temp_dir().join(format!("acpmux-agy-skip-{}", uuid::Uuid::now_v7()));
    let store = crate::store::LocalStore::new(dir.join("sessions"), 64 << 20).unwrap();
    let hub = hub(Box::new(store));
    hub.store.save(&meta("s")).unwrap();

    let child = "7d937ffe-46a3-4a30-a067-e04b3951b29d";
    let mut seq = 0u64;
    let mut next = || {
        seq += 1;
        seq
    };

    hub.store.append("s", &prompt(next(), "hello parent")).unwrap();
    for i in 0..40usize {
        // Ignored AGY child bare tool update
        hub.store
            .append(
                "s",
                &EventRecord {
                    seq: next(),
                    at: i as u64 + 10,
                    dir: "in".into(),
                    kind: "tool_call_update".into(),
                    msg: json!({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "_meta": {"acpmux": {"subagent": "call_parent_sub"}},
                            "sessionId": "parent-sess",
                            "update": {
                                "sessionUpdate": "tool_call_update",
                                "toolCallId": format!("{child}:call_{i}"),
                                "args": {"CommandLine": "x".repeat(2000)}
                            }
                        }
                    }),
                    host_seq: None,
                },
            )
            .unwrap();
        // Incoming agent permission request (never a session/update)
        hub.store
            .append(
                "s",
                &EventRecord {
                    seq: next(),
                    at: i as u64 + 10,
                    dir: "in".into(),
                    kind: "session/request_permission".into(),
                    msg: json!({
                        "id": format!("{i}"),
                        "jsonrpc": "2.0",
                        "method": "session/request_permission",
                        "params": {"sessionId": "parent-sess", "toolCall": {"args": "y".repeat(2000)}}
                    }),
                    host_seq: None,
                },
            )
            .unwrap();
    }
    hub.store.append("s", &chunk(next(), "m2", "parent done")).unwrap();
    hub.store.flush_session("s").unwrap();

    // Backward scan
    let parsed_before = crate::store::PARSED_LINES.with(|n| n.get());
    let back =
        hub.events_page("s", 0, None, 100, Some(OPEN_BYTES), true, &transcript(true)).unwrap();
    let parsed_back = crate::store::PARSED_LINES.with(|n| n.get()) - parsed_before;
    assert_eq!(back.events.len(), 2, "only the 2 parent records should match");
    assert_eq!(
        parsed_back, 2,
        "all 80 ignored child tool + request_permission lines must skip unparsed (back)"
    );

    // Forward scan
    let parsed_before = crate::store::PARSED_LINES.with(|n| n.get());
    let fwd =
        hub.events_page("s", 0, None, 100, Some(OPEN_BYTES), false, &transcript(true)).unwrap();
    let parsed_fwd = crate::store::PARSED_LINES.with(|n| n.get()) - parsed_before;
    assert_eq!(fwd.events.len(), 2);
    assert_eq!(
        parsed_fwd, 2,
        "all 80 ignored child tool + request_permission lines must skip unparsed (fwd)"
    );

    // Explicit subagent read MUST still see all 40 child tool updates.
    let sub_filter = transcript(false).of_subagent(Some("call_parent_sub"));
    let sub_page = hub.events_page("s", 0, None, 100, None, true, &sub_filter).unwrap();
    assert_eq!(sub_page.events.len(), 40);

    let _ = std::fs::remove_dir_all(&dir);
}
