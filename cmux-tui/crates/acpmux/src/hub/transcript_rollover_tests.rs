#![cfg(acpmux_tests_hub)]
use super::*;
use serde_json::json;

const SID: &str = "11111111-2222-3333-4444-555555555555";
const NEW: &str = "99999999-8888-7777-6666-555555555555";

fn dir(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!(
        "acpmux-rollover-{name}-{}-{}",
        std::process::id(),
        crate::store::now_ms()
    ));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn line(v: Value) -> String {
    let mut v = v;
    if v.is_object() && v.get("sessionId").is_none() && v.get("type").is_some() {
        v["sessionId"] = json!(SID);
    }
    serde_json::to_string(&v).unwrap() + "\n"
}

fn prompt(uuid: &str, text: &str) -> String {
    line(json!({"type": "user", "uuid": uuid, "message": {"role": "user", "content": text}}))
}

fn boundary(uuid: &str) -> String {
    line(json!({"type": "system", "subtype": "compact_boundary", "uuid": uuid, "parentUuid": null,
        "logicalParentUuid": "old", "content": "Conversation compacted"}))
}

fn summary(uuid: &str) -> String {
    line(json!({"type": "user", "uuid": uuid, "parentUuid": "b", "isCompactSummary": true,
        "message": {"role": "user", "content": "This session continues from an earlier one."}}))
}

fn call(uuid: &str, id: &str) -> String {
    line(json!({"type": "assistant", "uuid": uuid, "message": {"role": "assistant", "content": [
        {"type": "tool_use", "id": id, "name": "Bash", "input": {"command": "ls"}}]}}))
}

fn result(uuid: &str, id: &str) -> String {
    line(json!({"type": "user", "uuid": uuid, "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": id, "content": "ok"}]}}))
}

fn write(d: &Path, parts: &[String]) -> PathBuf {
    let f = d.join(format!("{SID}.jsonl"));
    std::fs::write(&f, parts.concat()).unwrap();
    f
}

fn records(p: &Path) -> Vec<Value> {
    std::fs::read_to_string(p).unwrap().lines().map(|l| serde_json::from_str(l).unwrap()).collect()
}

#[test]
fn continues_from_the_last_compaction_under_the_new_id() {
    let d = dir("last");
    let f = write(
        &d,
        &[
            prompt("p0", "first"),
            boundary("b0"),
            summary("s0"),
            prompt("p1", "second"),
            boundary("b1"),
            summary("s1"),
            prompt("p2", "third"),
            call("a2", "t2"),
            result("r2", "t2"),
        ],
    );
    let before = std::fs::read(&f).unwrap();
    let c = continuation_claude(&f, NEW, TAIL_MAX_BYTES).unwrap();
    assert_eq!(c.path, d.join(format!("{NEW}.jsonl")));
    assert_eq!(c.from_bytes, before.len() as u64);
    assert_eq!(c.bytes, std::fs::metadata(&c.path).unwrap().len());
    let out = records(&c.path);
    let uuids: Vec<&str> = out.iter().map(|r| r["uuid"].as_str().unwrap()).collect();
    assert_eq!(uuids, ["b1", "s1", "p2", "a2", "r2"]);
    assert!(out.iter().all(|r| r["sessionId"] == NEW));
    // Nothing but the id changes: the boundary's links stay as Claude Code wrote them.
    assert_eq!(out[0]["logicalParentUuid"], "old");
    assert_eq!(out[1]["isCompactSummary"], true);
    // The original is never touched.
    assert_eq!(std::fs::read(&f).unwrap(), before);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn refuses_without_a_compaction_in_the_tail() {
    let d = dir("none");
    let f = write(&d, &[prompt("p0", "first"), call("a0", "t0"), result("r0", "t0")]);
    let e = continuation_claude(&f, NEW, TAIL_MAX_BYTES).unwrap_err();
    assert!(e.to_string().contains("no compaction"), "{e}");
    assert!(!d.join(format!("{NEW}.jsonl")).exists());
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn looks_only_at_the_newest_tail() {
    // A compaction older than the tail is out of reach: the read stays bounded however big the
    // transcript, and the partial line the tail starts in is skipped, never parsed as a record.
    let d = dir("tail");
    let filler: String = (0..200).map(|i| prompt(&format!("f{i}"), &"y".repeat(200))).collect();
    let f = write(&d, &[boundary("b0"), summary("s0"), filler.clone()]);
    let tail = filler.len() as u64 - 17;
    assert!(continuation_claude(&f, NEW, tail).is_err());
    let f = write(&d, &[filler.clone(), boundary("b1"), summary("s1"), prompt("p", "now")]);
    let c = continuation_claude(&f, NEW, 4096).unwrap();
    assert_eq!(records(&c.path)[0]["uuid"], "b1");
    assert_eq!(c.records, 3);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_boundary_mentioned_in_text_is_not_one() {
    let d = dir("text");
    let f = write(
        &d,
        &[boundary("b0"), summary("s0"), prompt("p1", "what is a compact_boundary record?")],
    );
    let c = continuation_claude(&f, NEW, TAIL_MAX_BYTES).unwrap();
    assert_eq!(records(&c.path)[0]["uuid"], "b0");
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn refuses_a_tool_call_without_a_result() {
    let d = dir("open");
    let f = write(&d, &[boundary("b0"), summary("s0"), prompt("p1", "go"), call("a1", "t1")]);
    let e = continuation_claude(&f, NEW, TAIL_MAX_BYTES).unwrap_err();
    assert!(e.to_string().contains("no result"), "{e}");
    assert!(!d.join(format!("{NEW}.jsonl")).exists());
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn rollover_preflight_refuses_unusable_tails_without_writing_a_copy() {
    let d = dir("preflight");
    for parts in [
        vec![prompt("p0", "no boundary")],
        vec![boundary("b0"), summary("s0"), call("a0", "t0")],
        vec![boundary("b0"), summary("s0"), "malformed record\n".to_owned()],
    ] {
        let f = write(&d, &parts);
        let before = std::fs::read(&f).unwrap();
        assert!(preflight_claude(&f, TAIL_MAX_BYTES).is_err());
        assert_eq!(std::fs::read(&f).unwrap(), before);
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 1);
    }
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn rollover_preflight_is_read_only_and_final_copy_includes_late_records() {
    let d = dir("preflight-final");
    let f = write(&d, &[boundary("b0"), summary("s0"), prompt("p0", "before shutdown")]);
    let before = std::fs::read(&f).unwrap();
    preflight_claude(&f, TAIL_MAX_BYTES).unwrap();
    assert_eq!(std::fs::read(&f).unwrap(), before);
    assert_eq!(std::fs::read_dir(&d).unwrap().count(), 1);

    // Simulate a final write between preflight and harness exit. A newly outstanding
    // call must cause the final copy to fail, even though the preflight passed.
    let mut append = std::fs::OpenOptions::new().append(true).open(&f).unwrap();
    append.write_all(call("a0", "t0").as_bytes()).unwrap();
    assert!(continuation_claude(&f, NEW, TAIL_MAX_BYTES).is_err());
    assert!(!d.join(format!("{NEW}.jsonl")).exists());
    append.write_all(result("r0", "t0").as_bytes()).unwrap();
    drop(append);

    let final_bytes = std::fs::read(&f).unwrap();
    let c = continuation_claude(&f, NEW, TAIL_MAX_BYTES).unwrap();
    assert_eq!(c.from_bytes, final_bytes.len() as u64);
    let ids: Vec<String> =
        records(&c.path).iter().map(|r| r["uuid"].as_str().unwrap().to_owned()).collect();
    assert_eq!(ids, ["b0", "s0", "p0", "a0", "r0"]);
    assert_eq!(std::fs::read(&f).unwrap(), final_bytes);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn never_writes_over_a_file() {
    let d = dir("over");
    let f = write(&d, &[boundary("b0"), summary("s0"), prompt("p1", "go")]);
    std::fs::write(d.join(format!("{NEW}.jsonl")), "keep").unwrap();
    assert!(continuation_claude(&f, NEW, TAIL_MAX_BYTES).is_err());
    assert_eq!(std::fs::read_to_string(d.join(format!("{NEW}.jsonl"))).unwrap(), "keep");
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn bound_is_on_by_default_and_the_env_sets_or_ends_it() {
    assert_eq!(bound_with(None), Some(256 << 20));
    assert_eq!(bound_with(Some("")), Some(ROLLOVER_BYTES));
    assert_eq!(bound_with(Some("1048576")), Some(1 << 20));
    assert_eq!(bound_with(Some("0")), None);
    assert_eq!(bound_with(Some("off")), None);
    assert_eq!(bound_with(Some("junk")), Some(ROLLOVER_BYTES));
}

#[test]
fn a_continuation_of_a_big_transcript_reads_only_its_tail() {
    // The duress case: a transcript far past the bound, its last compaction near the end.
    let d = dir("big");
    let f = d.join(format!("{SID}.jsonl"));
    {
        let mut out = std::io::BufWriter::new(std::fs::File::create(&f).unwrap());
        let old = prompt("old", &"z".repeat(4000));
        for _ in 0..(80 << 20) / old.len() {
            out.write_all(old.as_bytes()).unwrap();
        }
        for part in [boundary("b"), summary("s"), prompt("p", "now")] {
            out.write_all(part.as_bytes()).unwrap();
        }
    }
    let started = std::time::Instant::now();
    let c = continuation_claude(&f, NEW, TAIL_MAX_BYTES).unwrap();
    let took = started.elapsed();
    assert_eq!(c.records, 3);
    // Past the tail looked at: what is before it is never read.
    assert!(c.from_bytes > TAIL_MAX_BYTES && c.bytes < 4096, "{c:?}");
    eprintln!("continuation of {} MiB took {took:?}", c.from_bytes >> 20);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_process_on_another_id_is_adopted_and_the_same_or_a_foreign_one_is_not() {
    // The `claude` wrapper forked the resume: the process runs on NEW, the chat recorded SID.
    assert_eq!(
        adoption(Some("claude"), Some(SID), Some(NEW)),
        Some((SID.to_owned(), NEW.to_owned()))
    );
    assert_eq!(adoption(None, Some(SID), Some(NEW)), Some((SID.to_owned(), NEW.to_owned())));
    assert_eq!(adoption(Some("claude"), Some(SID), Some(SID)), None);
    assert_eq!(adoption(Some("claude"), Some(SID), None), None);
    assert_eq!(adoption(Some("claude"), None, Some(NEW)), None);
    assert_eq!(adoption(Some("non-claude"), Some(SID), Some(NEW)), None);
    assert_eq!(adoption(Some("claude"), Some(SID), Some("../elsewhere")), None);
}

#[test]
fn a_start_continues_a_transcript_at_or_past_the_bound_and_resumes_one_below_it() {
    let d = dir("start");
    let f =
        write(&d, &[prompt("p0", "first"), boundary("b1"), summary("s1"), prompt("p2", "last")]);
    let len = std::fs::metadata(&f).unwrap().len();
    // Below the bound: resumed as it is, nothing written.
    assert!(continuation_at_start(&f, len, len + 1, NEW).is_none());
    assert!(!d.join(format!("{NEW}.jsonl")).exists());
    // At the bound: continued from its last compaction under the new id.
    let c = continuation_at_start(&f, len, len, NEW).unwrap().unwrap();
    let uuids: Vec<String> =
        records(&c.path).iter().map(|r| r["uuid"].as_str().unwrap().to_owned()).collect();
    assert_eq!(uuids, ["b1", "s1", "p2"]);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_start_past_the_bound_with_a_call_open_resumes_the_original() {
    let d = dir("start-open");
    let f = write(&d, &[boundary("b1"), summary("s1"), call("a1", "t1")]);
    let len = std::fs::metadata(&f).unwrap().len();
    assert!(continuation_at_start(&f, len, 1, NEW).unwrap().is_err());
    assert!(!d.join(format!("{NEW}.jsonl")).exists());
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_rollover_lookup_cannot_be_reused_for_another_transcript_source() {
    let before: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "s", "name": "s",
        "harness": "claude", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1,
        "agentSessionId": SID, "agentSessionFamily": "claude"
    }))
    .unwrap();
    let mut now = before.clone();
    assert!(same_rollover_source(&before, &now));
    now.name = "renamed".into();
    assert!(same_rollover_source(&before, &now));
    now.agent_session_id = Some(NEW.into());
    assert!(!same_rollover_source(&before, &now));
    now = before.clone();
    now.harness = "claude-other-account".into();
    assert!(!same_rollover_source(&before, &now));
    now = before.clone();
    now.chat_store = Some(PathBuf::from("/tmp/other-store"));
    assert!(!same_rollover_source(&before, &now));
    now = before.clone();
    now.credential_connection = Some("other-account".into());
    assert!(!same_rollover_source(&before, &now));
}

/// A rollover record as `rollover_at_start` writes it.
fn at_start(from: &str, to: &str, dir: &Path, bytes: u64) -> Value {
    json!({"applied": true, "at": "start", "agentSessionId": to, "previousAgentSessionId": from,
        "original": dir.join(format!("{from}.jsonl")), "bytesBefore": 9, "records": 1, "bound": 1,
        "continuation": dir.join(format!("{to}.jsonl")), "bytesAfter": bytes})
}

#[test]
fn a_chat_continues_only_the_conversation_its_own_record_names() {
    let rollovers: Vec<Recorded> =
        recorded(&at_start(SID, NEW, Path::new("/c/projects/p"), 5)).into_iter().collect();
    assert!(continues(&rollovers, SID, NEW));
    // Not the other way round, and no id the record does not name.
    assert!(!continues(&rollovers, NEW, SID));
    assert!(!continues(&rollovers, SID, "another"));
    assert!(!continues(&rollovers, "another", NEW));
    assert!(!continues(&[], SID, NEW));
    // A rollover that was not applied, or a record that does not name both files, records none.
    assert_eq!(recorded(&json!({"applied": false, "reason": "under the bound"})), None);
    let mut partial = at_start(SID, NEW, Path::new("/c/projects/p"), 5);
    partial.as_object_mut().unwrap().remove("continuation");
    assert_eq!(recorded(&partial), None);
    // One made after a turn is recorded too, and is not a start's.
    let mut after_turn = at_start(SID, NEW, Path::new("/c/projects/p"), 5);
    after_turn.as_object_mut().unwrap().remove("at");
    assert!(recorded(&after_turn).is_some_and(|r| !r.at_start && r.from == SID && r.to == NEW));
}

#[test]
fn only_a_starts_own_untouched_copy_beside_the_original_is_unused() {
    let d = dir("unused");
    let original = write(&d, &[prompt("p", "hello")]);
    let copy = d.join(format!("{NEW}.jsonl"));
    std::fs::write(&copy, "copy\n").unwrap();
    let made = recorded(&at_start(SID, NEW, &d, 5)).unwrap();
    assert_eq!(made.original, original);
    assert_eq!(unused_copy(&made), Some(copy.as_path()));
    // Made after a turn: the chat ran on it.
    assert_eq!(unused_copy(&Recorded { at_start: false, ..made.clone() }), None);
    // Not the size it was written at: something was added.
    assert_eq!(unused_copy(&Recorded { bytes: 4, ..made.clone() }), None);
    // Never the original, a file not named for the continuation's id, or one elsewhere.
    let whole = std::fs::metadata(&original).unwrap().len();
    let named_original = Recorded { continuation: original.clone(), bytes: whole, ..made.clone() };
    assert_eq!(unused_copy(&named_original), None);
    let same = Recorded { to: SID.into(), ..named_original };
    assert_eq!(unused_copy(&same), None);
    let elsewhere = dir("unused-elsewhere").join(format!("{NEW}.jsonl"));
    std::fs::write(&elsewhere, "copy\n").unwrap();
    assert_eq!(unused_copy(&Recorded { continuation: elsewhere.clone(), ..made.clone() }), None);
    // Gone already.
    std::fs::remove_file(&copy).unwrap();
    assert_eq!(unused_copy(&made), None);
    let _ = std::fs::remove_dir_all(&d);
    let _ = std::fs::remove_dir_all(elsewhere.parent().unwrap());
}
