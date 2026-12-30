//! Compacting a closed chat's log (`store/compact.rs`).

use super::*;
use serde_json::json;

struct Home(PathBuf);

impl Home {
    fn new() -> (Self, LocalStore) {
        let path = std::env::temp_dir().join(format!("acpmux-compact-{}", uuid::Uuid::now_v7()));
        let store = LocalStore::new(path.join("sessions"), 64 * 1024).unwrap();
        (Self(path), store)
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn closed(store: &LocalStore, id: &str) {
    let meta = json!({
        "schema": META_SCHEMA, "id": id, "name": "old chat", "harness": "claude",
        "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 2,
    });
    store.save(&serde_json::from_value(meta).unwrap()).unwrap();
}

fn record(seq: u64, dir: &str, kind: &str, msg: Value) -> EventRecord {
    EventRecord { seq, at: seq, dir: dir.into(), kind: kind.into(), msg, host_seq: None }
}

/// A chat's log as a working agent leaves it: its prompt, the harness's raw lines (a request's
/// stream, its message with usage, a retry, a tool result), a tool call with a long output, the
/// agent's answer.
fn chat(store: &LocalStore, id: &str) -> Vec<EventRecord> {
    let output = "line of build output\n".repeat(600);
    let update = |kind: &str, update: Value| json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": {"sessionUpdate": kind, "toolCallId": "t1", "status": "completed", "title": "Run the build", "content": update}}});
    let stream = |event: Value, parent: Value| json!({"type": "stream_event", "event": event, "parent_tool_use_id": parent, "session_id": "s"});
    let delta = json!({"type": "content_block_delta", "delta": {"text": "x"}});
    let records = vec![
        record(1, "mux", "created", json!({"name": "old chat"})),
        record(2, "mux", "user_message", json!({"text": "remember pelican", "promptId": "p1"})),
        record(
            3,
            "out",
            "claude.stdin",
            json!({"type": "user", "message": {"content": "p".repeat(3000)}}),
        ),
        // The request's start and first token stay; the rest of its stream and a subagent's go.
        record(
            4,
            "in",
            "claude.stream_event",
            stream(json!({"type": "message_start", "message": {"id": "m1"}}), Value::Null),
        ),
        record(5, "in", "claude.stream_event", stream(delta.clone(), Value::Null)),
        record(6, "in", "claude.stream_event", stream(delta.clone(), Value::Null)),
        record(7, "in", "claude.stream_event", stream(delta, json!("toolu_sub"))),
        record(
            8,
            "in",
            "claude.assistant",
            json!({"type": "assistant", "parent_tool_use_id": null, "message": {"id": "m1", "model": "opus", "usage": {"input_tokens": 7, "output_tokens": 9}, "content": [{"type": "text", "text": "z".repeat(4000)}]}}),
        ),
        record(
            9,
            "in",
            "claude.system.api_retry",
            json!({"type": "system", "subtype": "api_retry", "attempt": 2, "max_retries": 10, "error": "overloaded"}),
        ),
        record(
            10,
            "in",
            "claude.user",
            json!({"type": "user", "isReplay": false, "tool_use_result": {"file": {"filePath": "/x", "content": "f".repeat(5000)}}}),
        ),
        record(11, "in", "tool_call", update("tool_call", json!([]))),
        record(
            12,
            "in",
            "tool_call_update",
            update(
                "tool_call_update",
                json!([{"type": "content", "content": {"type": "text", "text": output}}]),
            ),
        ),
        record(13, "in", "codex.response", json!({"text": "y".repeat(3000)})),
        record(
            14,
            "in",
            "agent_message_chunk",
            json!({"params": {"update": {"content": {"text": "echo: pelican ".repeat(400)}}}}),
        ),
        record(15, "mux", "status", json!({"status": "closed"})),
    ];
    closed(store, id);
    for r in &records {
        store.append(id, r).unwrap();
    }
    store.close_log(id);
    records
}

fn log(store: &LocalStore, id: &str) -> Vec<EventRecord> {
    store.events(id, 0, usize::MAX).unwrap()
}

fn bytes(store: &LocalStore, id: &str) -> Vec<(PathBuf, Vec<u8>)> {
    let mut files: Vec<_> = std::fs::read_dir(store.dir(id).join("events"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .map(|p| (p.clone(), std::fs::read(&p).unwrap()))
        .collect();
    files.sort();
    files
}

#[test]
fn compaction_cuts_long_strings_and_keeps_every_field_a_reader_takes() {
    let (_home, store) = Home::new();
    let before = chat(&store, "c1");
    let staged =
        store.stage_compaction("c1", CompactMode::Write { archive: None }).unwrap().unwrap();
    let stats = staged.stats;
    assert!(store.commit_compaction("c1", staged).unwrap());
    assert_eq!((stats.dropped, stats.trimmed), (2, 5), "{stats:?}");
    assert!(stats.bytes_after * 3 < stats.bytes_before, "{stats:?}");

    let after = log(&store, "c1");
    let seqs: Vec<u64> = after.iter().map(|r| r.seq).collect();
    assert_eq!(
        seqs,
        [1, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13, 14, 15],
        "only stream lines no request timing reads go; every seq is kept"
    );
    let get = |seq: u64| after.iter().find(|r| r.seq == seq).unwrap();
    let was = |seq: u64| before.iter().find(|r| r.seq == seq).unwrap();
    // The prompt, the answer, the timing lines, the retry and the chat's own records are as
    // they were.
    for seq in [1, 2, 4, 5, 9, 11, 14, 15] {
        assert_eq!(get(seq), was(seq), "{seq}");
    }
    // A raw message keeps what OptChat reads (`fold.rs`): its id, model and usage.
    let message = &get(8).msg["message"];
    assert_eq!(
        (&message["id"], &message["model"], &message["usage"]),
        (
            &was(8).msg["message"]["id"],
            &was(8).msg["message"]["model"],
            &was(8).msg["message"]["usage"]
        )
    );
    assert_eq!(get(8).msg["parent_tool_use_id"], Value::Null);
    assert_eq!(get(10).msg["isReplay"], false);
    assert_eq!(get(10).msg["tool_use_result"]["file"]["filePath"], "/x");
    let update = &get(12).msg["params"]["update"];
    assert_eq!(update["status"], "completed", "{update}");
    assert_eq!(update["title"], "Run the build");
    let text = update["content"][0]["content"]["text"].as_str().unwrap();
    assert!(
        text.starts_with("line of build output") && text.ends_with("removed by log retention]")
    );
    assert!(text.len() < 700, "{}", text.len());
    assert_eq!(store.compacted_seq("c1"), Some(15));
}

/// A tool result's image (a Claude Read of a PNG) is not cut to a broken prefix: its data goes
/// whole, so the pane falls back to the image's path, and the call keeps its text and status.
#[test]
fn compaction_drops_a_long_image_whole_instead_of_cutting_it() {
    let (_home, store) = Home::new();
    closed(&store, "c2");
    let image = json!({"type": "image", "mimeType": "image/png", "data": "A".repeat(4000)});
    let small = json!({"type": "image", "mimeType": "image/png", "data": "QUFB"});
    let update = json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a",
        "update": {"sessionUpdate": "tool_call_update", "toolCallId": "r1", "status": "completed",
        "content": [{"type": "content", "content": {"type": "text", "text": ""}},
                    {"type": "content", "content": image}, {"type": "content", "content": small}]}}});
    store.append("c2", &record(1, "in", "tool_call_update", update)).unwrap();
    store.close_log("c2");
    let staged =
        store.stage_compaction("c2", CompactMode::Write { archive: None }).unwrap().unwrap();
    assert!(store.commit_compaction("c2", staged).unwrap());
    let after = log(&store, "c2");
    let content = &after[0].msg["params"]["update"]["content"];
    assert_eq!(content[0]["content"]["text"], "");
    assert_eq!(content[1]["content"], json!({"type": "image", "mimeType": "image/png"}));
    assert_eq!(content[2]["content"]["data"], "QUFB", "a small image stays");
    assert_eq!(after[0].msg["params"]["update"]["status"], "completed");
}

#[test]
fn a_compacted_closed_chat_is_never_taken_for_a_purged_one() {
    let (_home, store) = Home::new();
    // A log of a subagent's stream only: nothing of it stays.
    closed(&store, "raw");
    let line = json!({"event": {"type": "content_block_delta"}, "parent_tool_use_id": "toolu_1"});
    store.append("raw", &record(1, "in", "claude.stream_event", line)).unwrap();
    store.close_log("raw");
    let staged =
        store.stage_compaction("raw", CompactMode::Write { archive: None }).unwrap().unwrap();
    assert!(store.commit_compaction("raw", staged).unwrap());
    assert!(log(&store, "raw").is_empty());
    let listed: Vec<String> = store.list().unwrap().into_iter().map(|m| m.id).collect();
    assert_eq!(listed, ["raw"], "the compacted chat still lists");
}

#[test]
fn a_dry_run_measures_and_changes_nothing() {
    let (_home, store) = Home::new();
    chat(&store, "c1");
    let files = bytes(&store, "c1");
    let staged = store.stage_compaction("c1", CompactMode::DryRun).unwrap().unwrap();
    assert!(staged.stats.bytes_after < staged.stats.bytes_before);
    assert!(!store.commit_compaction("c1", staged).unwrap(), "a dry run never commits");
    assert!(bytes(&store, "c1") == files, "a dry run wrote nothing");
    assert_eq!(store.compacted_seq("c1"), None);
}

#[test]
fn a_log_written_since_it_was_read_is_left_whole() {
    let (_home, store) = Home::new();
    chat(&store, "c1");
    let staged =
        store.stage_compaction("c1", CompactMode::Write { archive: None }).unwrap().unwrap();
    store.append("c1", &record(16, "mux", "status", json!({"status": "idle"}))).unwrap();
    store.close_log("c1");
    let files: Vec<_> = bytes(&store, "c1")
        .into_iter()
        .filter(|(p, _)| p.extension() != Some("compact".as_ref()))
        .collect();
    assert!(!store.commit_compaction("c1", staged).unwrap());
    assert!(bytes(&store, "c1") == files, "the log as it was, and no compacted copy beside it");
    assert_eq!(log(&store, "c1").len(), 16);
}

/// The folders a pass archived chat `id` into, oldest first.
fn passes(archive: &Path, id: &str) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> =
        std::fs::read_dir(archive.join(id)).unwrap().map(|e| e.unwrap().path()).collect();
    dirs.sort();
    dirs
}

#[test]
fn archive_mode_keeps_the_old_segments() {
    let (home, store) = Home::new();
    chat(&store, "c1");
    let original = bytes(&store, "c1");
    let archive = home.0.join("backup").join("archive");
    let mode = CompactMode::Write { archive: Some(&archive) };
    let staged = store.stage_compaction("c1", mode).unwrap().unwrap();
    assert!(store.commit_compaction("c1", staged).unwrap());
    let first = passes(&archive, "c1");
    assert_eq!(first.len(), 1);
    let kept_all = |pass: &Path| {
        for (path, content) in &original {
            let kept = pass.join("events").join(path.file_name().unwrap());
            assert!(std::fs::read(&kept).unwrap() == *content, "{}", kept.display());
        }
        assert!(pass.join("session.json").exists());
    };
    kept_all(&first[0]);
    // A pass done again (a crash left the record incomplete) archives into a folder of its own:
    // the first pass's copies of the original log stay.
    let mut marker: Value =
        serde_json::from_slice(&std::fs::read(store.marker("c1")).unwrap()).unwrap();
    marker["complete"] = json!(false);
    std::fs::write(store.marker("c1"), marker.to_string()).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(2));
    let staged = store.stage_compaction("c1", mode).unwrap().unwrap();
    assert!(store.commit_compaction("c1", staged).unwrap());
    assert_eq!(passes(&archive, "c1").len(), 2);
    kept_all(&first[0]);
    // Appends after it go to the compacted log.
    store.append("c1", &record(16, "mux", "status", json!({"status": "idle"}))).unwrap();
    assert_eq!(log(&store, "c1").last().map(|r| r.seq), Some(16));
}

#[test]
fn a_compaction_a_crash_cut_short_is_done_again_and_still_lists() {
    let (_home, store) = Home::new();
    chat(&store, "c1");
    // What a crash between the record and the renames leaves: the record, not yet complete.
    let marker = json!({"lastSeq": 15, "at": 1, "complete": false, "bytesBefore": 0, "bytesAfter": 0, "dropped": 0, "trimmed": 0});
    std::fs::write(store.marker("c1"), marker.to_string()).unwrap();
    assert_eq!(store.compacted_seq("c1"), None, "a later pass compacts it again");
    let staged =
        store.stage_compaction("c1", CompactMode::Write { archive: None }).unwrap().unwrap();
    assert!(store.commit_compaction("c1", staged).unwrap());
    assert_eq!(store.compacted_seq("c1"), Some(15));
    assert_eq!(store.list().unwrap().len(), 1);
}

/// huge-blue, 2026-10-27: `--archive ~/archive/...` was refused because `~/archive` is
/// group-writable, and the pass archived nothing.
#[cfg(unix)]
#[test]
fn an_archive_under_a_group_writable_folder_is_kept_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let (home, store) = Home::new();
    chat(&store, "c1");
    let shared = home.0.join("shared");
    std::fs::create_dir_all(&shared).unwrap();
    std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o775)).unwrap();
    let archive = shared.join("archive");
    let mode = CompactMode::Write { archive: Some(&archive) };
    let staged = store.stage_compaction("c1", mode).unwrap().unwrap();
    assert!(store.commit_compaction("c1", staged).unwrap());
    let pass = &passes(&archive, "c1")[0];
    for dir in [archive.clone(), archive.join("c1"), pass.clone(), pass.join("events")] {
        let mode = std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o700, "{}", dir.display());
    }
    assert!(pass.join("events/000001.ndjson").exists());
}

/// Another account that may write a folder above the archive puts a link where the chat's folder
/// goes: the pass refuses, and nothing is written where the link points.
#[cfg(unix)]
#[test]
fn an_archive_folder_replaced_by_a_link_is_refused() {
    use std::os::unix::fs::PermissionsExt;
    let (home, store) = Home::new();
    chat(&store, "c1");
    let archive = home.0.join("archive");
    let elsewhere = home.0.join("elsewhere");
    std::fs::create_dir_all(&archive).unwrap();
    std::fs::create_dir_all(&elsewhere).unwrap();
    std::fs::set_permissions(&archive, std::fs::Permissions::from_mode(0o775)).unwrap();
    std::os::unix::fs::symlink(&elsewhere, archive.join("c1")).unwrap();
    let mode = CompactMode::Write { archive: Some(&archive) };
    assert!(store.stage_compaction("c1", mode).is_err());
    assert_eq!(std::fs::read_dir(&elsewhere).unwrap().count(), 0, "nothing went through the link");
    // A chat folder another account made (writable by others) is refused too.
    std::fs::remove_file(archive.join("c1")).unwrap();
    std::fs::create_dir(archive.join("c1")).unwrap();
    std::fs::set_permissions(archive.join("c1"), std::fs::Permissions::from_mode(0o777)).unwrap();
    assert!(store.stage_compaction("c1", mode).is_err());
    assert_eq!(std::fs::read_dir(archive.join("c1")).unwrap().count(), 0);
    assert!(log(&store, "c1").len() == 15, "the log is as it was");
}

/// A link above the archive in a folder another account may write is refused; one only this user
/// could have made is followed.
#[cfg(unix)]
#[test]
fn a_link_above_the_archive_is_followed_only_when_no_one_else_could_have_made_it() {
    use std::os::unix::fs::PermissionsExt;
    let (home, store) = Home::new();
    chat(&store, "c1");
    let elsewhere = home.0.join("elsewhere");
    std::fs::create_dir_all(&elsewhere).unwrap();
    let shared = home.0.join("shared");
    std::fs::create_dir_all(&shared).unwrap();
    std::fs::set_permissions(&shared, std::fs::Permissions::from_mode(0o775)).unwrap();
    std::os::unix::fs::symlink(&elsewhere, shared.join("link")).unwrap();
    let archive = shared.join("link").join("archive");
    let mode = CompactMode::Write { archive: Some(&archive) };
    assert!(store.stage_compaction("c1", mode).is_err());
    assert_eq!(std::fs::read_dir(&elsewhere).unwrap().count(), 0, "nothing went through the link");
    // The same link in a folder only this user may write.
    let own = home.0.join("own");
    std::fs::create_dir_all(&own).unwrap();
    std::fs::set_permissions(&own, std::fs::Permissions::from_mode(0o700)).unwrap();
    std::os::unix::fs::symlink(&elsewhere, own.join("link")).unwrap();
    let archive = own.join("link").join("archive");
    let mode = CompactMode::Write { archive: Some(&archive) };
    let staged = store.stage_compaction("c1", mode).unwrap().unwrap();
    assert!(store.commit_compaction("c1", staged).unwrap());
    assert_eq!(passes(&elsewhere.join("archive"), "c1").len(), 1);
}

/// An older log's records the tap no longer logs, as no reader takes them back
/// (`unread_records.rs`), go at retention: a load's replay but its mode report, Claude Code's
/// thinking ticks, its hook callbacks with their answers (not a denial), and the thread a Codex
/// `thread/resume` answer carried.
#[test]
fn compaction_drops_the_records_no_reader_takes_back() {
    let (_home, store) = Home::new();
    let text = "an old answer ".repeat(400);
    let replay = |kind: &str, update: Value| {
        json!({"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": "a", "update": {"sessionUpdate": kind, "content": update}}})
    };
    let hook = |rid: &str| {
        json!({"type": "control_request", "request_id": rid, "request": {"subtype": "hook_callback",
            "callback_id": "cmux-repo-sync", "input": {"tool_input": {"command": "x".repeat(3000)}}}})
    };
    let answer = |rid: &str, output: Value| json!({"type": "control_response", "response": {"subtype": "success", "request_id": rid, "response": output}});
    let deny = json!({"hookSpecificOutput": {"permissionDecision": "deny"}});
    let turns: Vec<Value> =
        (0..40).map(|n| json!({"id": format!("t{n}"), "items": [{"text": text}]})).collect();
    let records = vec![
        record(1, "mux", "created", json!({"name": "old chat"})),
        record(
            2,
            "in",
            "codex.response",
            json!({"params": {"id": 2, "result": {"thread": {"id": "th", "preview": text, "turns": turns}}}}),
        ),
        record(
            3,
            "in",
            "agent_message_chunk.replay",
            replay("agent_message_chunk", json!({"text": text})),
        ),
        record(
            4,
            "in",
            "current_mode_update.replay",
            json!({"params": {"update": {"sessionUpdate": "current_mode_update", "currentModeId": "auto"}}}),
        ),
        record(
            5,
            "in",
            "claude.system.thinking_tokens",
            json!({"type": "system", "subtype": "thinking_tokens"}),
        ),
        record(6, "in", "claude.control_request", hook("r1")),
        record(7, "out", "claude.stdin", answer("r1", json!({}))),
        record(8, "in", "claude.control_request", hook("r2")),
        record(9, "out", "claude.stdin", answer("r2", deny)),
        record(10, "mux", "status", json!({"status": "closed"})),
    ];
    closed(&store, "u1");
    for r in &records {
        store.append("u1", r).unwrap();
    }
    store.close_log("u1");
    let staged =
        store.stage_compaction("u1", CompactMode::Write { archive: None }).unwrap().unwrap();
    let stats = staged.stats;
    assert!(store.commit_compaction("u1", staged).unwrap());
    let after = log(&store, "u1");
    let seqs: Vec<u64> = after.iter().map(|r| r.seq).collect();
    assert_eq!(seqs, [1, 2, 4, 9, 10], "{stats:?}");
    let answer = &after[1].msg["params"]["result"]["thread"];
    // The shape the tap logs since #47457 (`codex_app_server::logged`).
    assert_eq!(answer, &json!({"id": "th", "preview": text, "turnsOmitted": 40}));
    assert!(stats.bytes_after * 10 < stats.bytes_before, "{stats:?}");
}

/// A chat logged before the tap left out the `system/init` sections the last one had the same
/// (`claude_stdio::logged_init`) holds Claude's whole init at every turn. An unread-only pass
/// keeps the first whole and leaves each repeated section out of the others, noted as the tap
/// notes it; a changed section and every scalar stay. A second pass finds nothing more: the
/// log does not grow back.
#[test]
fn an_unread_pass_collapses_the_repeated_inits_an_old_log_kept() {
    let (_home, store) = Home::new();
    let commands: Vec<String> = (0..400).map(|i| format!("/command-{i}")).collect();
    let init = |uuid: &str, model: &str, tools: &[&str]| {
        json!({"type": "system", "subtype": "init", "session_id": "s", "uuid": uuid,
            "model": model, "tools": tools, "slash_commands": commands})
    };
    let records = [
        record(1, "in", "claude.system.init", init("u1", "m", &["Read"])),
        record(2, "in", "claude.system.init", init("u2", "m", &["Read"])),
        record(3, "in", "claude.system.init", init("u3", "m2", &["Read", "Edit"])),
        record(4, "mux", "status", json!({"status": "closed"})),
    ];
    closed(&store, "i1");
    for r in &records {
        store.append("i1", r).unwrap();
    }
    store.close_log("i1");
    let staged =
        store.stage_compaction("i1", CompactMode::Unread { archive: None }).unwrap().unwrap();
    let stats = staged.stats;
    assert!(store.commit_compaction("i1", staged).unwrap(), "{stats:?}");
    assert_eq!(stats.trimmed, 2, "{stats:?}");
    assert!(stats.bytes_after * 2 < stats.bytes_before, "{stats:?}");
    let after = log(&store, "i1");
    assert_eq!(after[0], records[0], "the first init stays whole");
    assert_eq!(after[3], records[3]);
    let second = &after[1].msg;
    assert_eq!(second["uuid"], "u2");
    assert_eq!(second["model"], "m");
    assert!(second.get("slash_commands").is_none() && second.get("tools").is_none());
    let mut noted: Vec<&str> = second["_acpmux"]["sameAsLastInit"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    noted.sort_unstable();
    assert_eq!(noted, ["slash_commands", "tools"]);
    let third = &after[2].msg;
    assert_eq!(third["tools"], json!(["Read", "Edit"]), "a changed section stays");
    assert_eq!(third["_acpmux"]["sameAsLastInit"], json!(["slash_commands"]));
    // Regrowth: the pass is idempotent, so a log it has bounded stays bounded.
    let again = store.stage_compaction("i1", CompactMode::UnreadDryRun).unwrap().map(|s| s.stats);
    assert!(again.is_none_or(|s| s.trimmed == 0 && s.dropped == 0), "{again:?}");
}

/// A chat logged before the tap left a prompt's bodies out (cmuxterm-hq#9263) holds each prompt
/// three times: the ACP request, Claude's stdin line (an image's bytes under `source`) and the
/// `user_message` a reader takes back. An unread-only pass leaves the two outbound copies' bodies
/// out, the transcript reads the same, and a second pass finds nothing more: the log does not
/// grow back past what the tap writes now.
#[test]
fn an_unread_pass_leaves_out_the_prompt_bodies_an_old_log_kept() {
    let (_home, store) = Home::new();
    let text = "a pasted prompt ".repeat(400);
    let image = "iVBORw0KGgo".repeat(2000);
    let records = [
        record(
            1,
            "out",
            "session/prompt",
            json!({"jsonrpc": "2.0", "id": 1,
            "method": "session/prompt", "params": {"sessionId": "a", "prompt": [
                {"type": "text", "text": text},
                {"type": "image", "mimeType": "image/png", "data": image}]}}),
        ),
        record(
            2,
            "out",
            "claude.stdin",
            json!({"type": "user", "session_id": "s",
            "message": {"role": "user", "content": [{"type": "text", "text": text},
                {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                    "data": image}}]}}),
        ),
        record(
            3,
            "in",
            "session/update",
            json!({"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": "a", "update": {"sessionUpdate": "user_message_chunk",
                "content": {"type": "text", "text": text}}}}),
        ),
        record(
            4,
            "out",
            "session/prompt",
            json!({"jsonrpc": "2.0", "id": 2,
            "method": "session/prompt", "params": {"sessionId": "a",
                "prompt": [{"type": "text", "text": "short"}]}}),
        ),
        record(5, "mux", "status", json!({"status": "closed"})),
    ];
    closed(&store, "p1");
    for r in &records {
        store.append("p1", r).unwrap();
    }
    store.close_log("p1");
    let staged =
        store.stage_compaction("p1", CompactMode::Unread { archive: None }).unwrap().unwrap();
    let stats = staged.stats;
    assert!(store.commit_compaction("p1", staged).unwrap(), "{stats:?}");
    assert_eq!(stats.trimmed, 2, "{stats:?}");
    assert!(stats.bytes_after * 4 < stats.bytes_before, "{stats:?}");
    let after = log(&store, "p1");
    let seqs: Vec<u64> = after.iter().map(|r| r.seq).collect();
    assert_eq!(seqs, [1, 2, 3, 4, 5]);
    for seq in [3, 4, 5] {
        assert_eq!(after[seq - 1], records[seq - 1], "{seq}");
    }
    assert_eq!(
        after[0].msg["params"]["prompt"],
        json!([{"type": "text"},
        {"type": "image", "mimeType": "image/png"}])
    );
    assert_eq!(
        after[1].msg["message"]["content"],
        json!([{"type": "text"},
        {"type": "image", "source": {"type": "base64", "media_type": "image/png"}}])
    );
    // Regrowth: the pass is idempotent, so a log it has bounded stays bounded.
    let again = store.stage_compaction("p1", CompactMode::UnreadDryRun).unwrap().map(|s| s.stats);
    assert!(again.is_none_or(|s| s.trimmed == 0 && s.dropped == 0), "{again:?}");
}

#[test]
fn compact_line_zero_dom_stream_and_tool_edge_cases() {
    let mut timing = Timing::default();
    let mut stats = Compaction::default();

    // `parent_tool_use_id: null` is NOT a subagent event, so `message_start` is kept.
    let start_null_parent = br#"{"seq":1,"at":1,"dir":"in","kind":"claude.stream_event","msg":{"parent_tool_use_id":null,"event":{"type":"message_start"}}}
"#;
    assert!(compact_line(start_null_parent, &mut timing, &mut stats).is_some());

    // First `content_block_delta` after `message_start` is kept, second is dropped.
    let delta = br#"{"seq":2,"at":2,"dir":"in","kind":"claude.stream_event","msg":{"event":{"type":"content_block_delta"}}}
"#;
    assert!(compact_line(delta, &mut timing, &mut stats).is_some());
    assert!(compact_line(delta, &mut timing, &mut stats).is_none());

    // Non-null `parent_tool_use_id` drops `message_start`.
    let sub_start = br#"{"seq":3,"at":3,"dir":"in","kind":"claude.stream_event","msg":{"parent_tool_use_id":"toolu_1","event":{"type":"message_start"}}}
"#;
    assert!(compact_line(sub_start, &mut timing, &mut stats).is_none());

    // Non-object `msg` falls back cleanly and drops (does not treat as corrupt).
    let non_obj = br#"{"seq":4,"at":4,"dir":"in","kind":"claude.stream_event","msg":null}
"#;
    assert!(compact_line(non_obj, &mut timing, &mut stats).is_none());

    // `subagent: null` is present so `tool_call` is NOT tracked as main agent's open tool.
    let sub_tool = br#"{"seq":5,"at":5,"dir":"in","kind":"tool_call","msg":{"params":{"_meta":{"acpmux":{"subagent":null}},"update":{"toolCallId":"t-sub","sessionUpdate":"tool_call"}}}}
"#;
    assert!(compact_line(sub_tool, &mut timing, &mut stats).is_some());
    assert!(!timing.unclosed_tools.contains("t-sub"));

    // Absent `subagent` tracks the main agent's open tool and removes on completion.
    let main_tool = br#"{"seq":6,"at":6,"dir":"in","kind":"tool_call","msg":{"params":{"update":{"toolCallId":"t-main","sessionUpdate":"tool_call"}}}}
"#;
    assert!(compact_line(main_tool, &mut timing, &mut stats).is_some());
    assert!(timing.unclosed_tools.contains("t-main"));
    let main_done = br#"{"seq":7,"at":7,"dir":"in","kind":"tool_call_update","msg":{"params":{"update":{"toolCallId":"t-main","status":"completed"}}}}
"#;
    assert!(compact_line(main_done, &mut timing, &mut stats).is_some());
    assert!(!timing.unclosed_tools.contains("t-main"));
}

#[test]
fn compact_line_rejects_array_shaped_nested_fields() {
    let mut timing = Timing::default();
    let mut stats = Compaction::default();

    let start = br#"{"seq":1,"at":1,"dir":"in","kind":"claude.stream_event","msg":{"event":{"type":"message_start"}}}
"#;
    assert!(compact_line(start, &mut timing, &mut stats).is_some());

    // Array-shaped `event` must NOT consume `awaiting_first_delta`, matching `Value::pointer`.
    let arr_event = br#"{"seq":2,"at":2,"dir":"in","kind":"claude.stream_event","msg":{"event":["content_block_delta"]}}
"#;
    assert!(compact_line(arr_event, &mut timing, &mut stats).is_none());

    // Next real `content_block_delta` must still be kept.
    let real_delta = br#"{"seq":3,"at":3,"dir":"in","kind":"claude.stream_event","msg":{"event":{"type":"content_block_delta"}}}
"#;
    assert!(compact_line(real_delta, &mut timing, &mut stats).is_some());

    // Array-shaped `params`/`update` must not register positional elements as an open tool.
    let arr_tool = br#"{"seq":4,"at":4,"dir":"in","kind":"tool_call","msg":{"params":[null,["t-arr",null,"tool_call"]]}}
"#;
    assert!(compact_line(arr_tool, &mut timing, &mut stats).is_some());
    assert!(!timing.unclosed_tools.contains("t-arr"));
}
