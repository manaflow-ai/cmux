//! What a chat's pack reuses (`pack_reuse.rs`): a line is judged the bytes its record writes
//! exactly as writing the whole record judged it; a pack through the seq the pack already ends
//! at, nothing stored since, writes and encodes nothing; an append packs only the open tail; a
//! kept trust holds in a build of the same line rules and not in one of other rules; and the
//! lines a pack is made of are pinned to [`pack_trust::PACK_LINE_RULES`].

use super::*;
use crate::store::{LocalStore, META_SCHEMA, SessionMeta};
use std::sync::atomic::Ordering::Relaxed;

/// A temporary root that is 0700 whatever the umask (a lane VM's 002 makes it group-writable,
/// and the store refuses a writable ancestor of its state folder).
fn private_tempdir() -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let root = tempfile::tempdir().unwrap();
    std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
    root
}

fn hub(sessions: &Path) -> Arc<Hub> {
    hub_in(sessions, crate::config::StoreMode::Memory)
}

/// A hub on the store at `sessions`; `Local` writes the log through, so a second hub on the
/// same folder (a relaunched daemon) reads the first one's records.
fn hub_in(sessions: &Path, mode: crate::config::StoreMode) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = mode;
    Hub::new(cfg, Box::new(LocalStore::new(sessions.to_owned(), 8 << 20).unwrap()))
}

fn chat(hub: &Hub, id: &str) -> Arc<Session> {
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": id, "name": id, "harness": "fake", "cwd": "/w",
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(id.to_owned(), session.clone());
    session
}

fn append(hub: &Hub, session: &Session, from: u64, records: u64) {
    for i in from..from + records {
        let text = format!("line {i} {}", "word ".repeat(400 + (i % 97) as usize));
        let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session.id, "update": {"sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": text}}}});
        hub.append(session, "in", "agent_message_chunk", msg);
    }
}

/// The judgement of writing the whole record again, as `emit_lines` made it before.
fn whole_judgement(line: &[u8]) -> Option<bool> {
    let head = serde_json::from_slice::<LoggedLine>(line).ok()?;
    let again = serde_json::to_vec(&head).ok()?;
    Some(again == line)
}

#[test]
fn a_line_writes_back_exactly_when_writing_its_record_does() {
    let lines: &[&str] = &[
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":{"a":1}}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":{"a":1},"hostSeq":7}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":"x,\"msg\":0"}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k,\"msg\":0","msg":[1,2]}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"é","msg":{"a":"é"}}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"é","msg":{"a":"é"}}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":{ "a":1}}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":{"b":1,"a":2}}"#,
        r#"{"seq":1, "at":2,"dir":"in","kind":"k","msg":{"a":1}}"#,
        r#"{"at":2,"seq":1,"dir":"in","kind":"k","msg":{"a":1}}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":0}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":null,"hostSeq":0}"#,
        r#"{"seq":01,"at":2,"dir":"in","kind":"k","msg":{}}"#,
        r#"{"seq":1,"at":2,"dir":"in","kind":"k","msg":{"a":1} }"#,
    ];
    let mut scratch = Vec::new();
    for line in lines {
        let line = line.as_bytes();
        let Some(want) = whole_judgement(line) else { continue };
        let head = serde_json::from_slice::<LoggedLine>(line).unwrap();
        let got = head.writes_back(line, &mut scratch);
        assert_eq!(got, want, "{}", String::from_utf8_lossy(line));
    }
    // The fast check is the whole one on a real log's lines too.
    let root = private_tempdir();
    let hub = hub(&root.path().join("sessions"));
    let session = chat(&hub, "reuse-lines");
    append(&hub, &session, 0, 50);
    let path = root.path().join("lines.ndjson");
    hub.write_lines(&session, 0, session.read_meta(|m| m.last_seq), &path).unwrap();
    let written = std::fs::read(&path).unwrap();
    let mut judged = 0;
    for line in written.split(|b| *b == b'\n').filter(|l| !l.is_empty()) {
        let Some(want) = whole_judgement(line) else { continue };
        let head = serde_json::from_slice::<LoggedLine>(line).unwrap();
        assert_eq!(head.writes_back(line, &mut scratch), want);
        judged += 1;
    }
    assert!(judged >= 50, "{judged}");
}

/// A pack through the seq the pack ends at, nothing stored since, does nothing: no line
/// written, no chunk encoded, the same manifest and digest; one record more packs only the open
/// tail, keeping every sealed segment; and the pack is the same pack a whole pack makes.
#[test]
fn an_unchanged_pack_does_nothing_and_an_append_packs_only_the_tail() {
    let root = private_tempdir();
    let hub = hub(&root.path().join("sessions"));
    let id = "reuse-unchanged";
    let session = chat(&hub, id);
    append(&hub, &session, 0, 6_000);
    let seal = hub.seal_pack(id).unwrap().unwrap();
    assert!(seal.manifest.segments.iter().any(|s| s.sealed), "a sealed segment");
    let store = hub.pack_store(id).unwrap();
    let through = session.read_meta(|m| m.last_seq);

    let work = root.path().join("first");
    let (first, _, digest) = hub.pack_through(&session, through, &store, &work).unwrap();

    let unchanged = pack_counters::PACKS_UNCHANGED.load(Relaxed);
    let work = root.path().join("again");
    let (again, stats, again_digest) = hub.pack_through(&session, through, &store, &work).unwrap();
    assert_eq!((&again, &again_digest), (&first, &digest));
    assert_eq!((stats.encoded_bytes, stats.new_chunks), (0, 0), "{stats:?}");
    assert_eq!(stats.kept_segments as usize, again.segments.len(), "{stats:?}");
    assert!(pack_counters::PACKS_UNCHANGED.load(Relaxed) > unchanged);
    assert!(!work.join("history.ndjson").exists(), "no line written");

    // A seal with nothing stored since is the same pack, made by nothing.
    let sealed_again = hub.seal_pack(id).unwrap().unwrap();
    assert_eq!(sealed_again.manifest, first);
    assert_eq!(sealed_again.stats.encoded_bytes, 0);

    // One record more: the sealed segments are kept, only the tail is encoded.
    append(&hub, &session, 6_000, 1);
    let through = session.read_meta(|m| m.last_seq);
    let sealed_n = first.segments.iter().filter(|s| s.sealed).count();
    let work = root.path().join("grown");
    let (grown, stats, _) = hub.pack_through(&session, through, &store, &work).unwrap();
    assert!(stats.kept_segments as usize >= sealed_n, "{stats:?}");
    assert!(stats.encoded_bytes < 9 << 20, "only the open tail: {stats:?}");
    let lines = root.path().join("whole.ndjson");
    hub.write_lines(&session, 0, through, &lines).unwrap();
    let fresh = pack::Store::new(root.path().join("fresh"));
    let (want, _) = pack::pack(&fresh, id, &[lines], &pack::Params::default(), true).unwrap();
    assert_eq!(grown, want, "the pack is the whole pack of the same lines");
}

/// A kept trust holds in a daemon of another build that writes the same lines, and not in one
/// of other line rules (or a build before the rules were kept).
#[test]
fn a_kept_trust_holds_across_builds_of_the_same_line_rules() {
    let root = private_tempdir();
    let hub = hub(&root.path().join("sessions"));
    let id = "reuse-builds";
    let session = chat(&hub, id);
    append(&hub, &session, 0, 6_000);
    hub.seal_pack(id).unwrap().unwrap();
    let store = hub.pack_store(id).unwrap();
    let stamp = hub.store.log_stamp(id).unwrap();
    let file = store.root().join(pack_trust::TRUST_FILE);
    let kept: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    assert_eq!(kept["rules"], json!(pack_trust::PACK_LINE_RULES));

    let rewrite = |build: &str, rules: Value| {
        let mut k = kept.clone();
        k["build"] = json!(build);
        k["rules"] = rules;
        std::fs::write(&file, serde_json::to_vec(&k).unwrap()).unwrap();
        hub.pack_checked.lock().unwrap().clear();
    };
    rewrite("some-other-build", json!(pack_trust::PACK_LINE_RULES));
    assert!(hub.pack_trusted(id, &store, stamp), "another build, the same lines");
    rewrite("some-other-build", json!(pack_trust::PACK_LINE_RULES + 1));
    assert!(!hub.pack_trusted(id, &store, stamp), "other line rules");
    rewrite("some-other-build", Value::Null);
    assert!(!hub.pack_trusted(id, &store, stamp), "a build before the rules were kept");
    drop(session);
}

/// The lines a pack is made of, pinned: a change to how `emit_lines` writes a chat's lines
/// changes this hash, and must bump [`pack_trust::PACK_LINE_RULES`] (so no daemon trusts a pack
/// of lines written by other rules) before this pin is updated to the new hash.
#[test]
fn the_pack_lines_are_pinned_to_their_rules() {
    let root = private_tempdir();
    let hub = hub(&root.path().join("sessions"));
    let session = chat(&hub, "reuse-rules");
    let records = [
        (
            "in",
            "agent_message_chunk",
            json!({"jsonrpc": "2.0", "method": "session/update",
            "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "hi é \u{1F600}"}}}}),
        ),
        (
            "out",
            "prompt",
            json!({"jsonrpc": "2.0", "id": 1, "method": "session/prompt",
            "params": {"sessionId": "s", "prompt": [{"type": "text", "text": "go"}]}}),
        ),
        (
            "in",
            "response",
            json!({"jsonrpc": "2.0", "id": 1, "result": {"stopReason": "end_turn"}}),
        ),
        (
            "in",
            "tool_call",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": "s", "update": {"sessionUpdate": "tool_call", "toolCallId": "t",
            "title": "ls", "kind": "execute", "status": "pending"}}}),
        ),
    ];
    for (dir, kind, msg) in records {
        hub.append(&session, dir, kind, msg);
    }
    let path = root.path().join("lines.ndjson");
    hub.write_lines(&session, 0, session.read_meta(|m| m.last_seq), &path).unwrap();
    let text = String::from_utf8(std::fs::read(&path).unwrap()).unwrap();
    // `at` is the clock's: pinned as 0.
    let pinned: String = text
        .lines()
        .map(|l| {
            let mut v: Value = serde_json::from_str(l).unwrap();
            v["at"] = json!(0);
            format!("{}\n", serde_json::to_string(&v).unwrap())
        })
        .collect();
    let hash = crate::sha256::sha256_hex(pinned.as_bytes());
    assert_eq!(
        (pack_trust::PACK_LINE_RULES, hash.as_str()),
        (1, "65f2d7571b55be4c2d8645b9f42413f5b773a345af6bafbd252a1db249a95c77"),
        "the pack lines changed: bump PACK_LINE_RULES, then pin the new hash\n{pinned}"
    );
}

/// The bench of the packs a chat makes again and again (ignored; `ACPMUX_PACK_BENCH_RECORDS`
/// records, default 20,000 of about 2 KB): `rounds` packs through the newest record of an
/// unchanged chat, then `rounds` packs each after one record more, in a fresh hub that holds a
/// kept trust (a daemon after a relaunch). Prints the thread CPU ms and bytes rendered a pack.
/// Run it with `ACPMUX_PACK_REUSE=0` for the packs before reuse, on the same build.
#[test]
#[ignore]
fn bench_repeated_packs() {
    let records: u64 = std::env::var("ACPMUX_PACK_BENCH_RECORDS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(20_000);
    let rounds = 10u64;
    let root = private_tempdir();
    let sessions = root.path().join("sessions");
    let id = "bench-packs";
    {
        let first = hub_in(&sessions, crate::config::StoreMode::Local);
        let session = chat(&first, id);
        append(&first, &session, 0, records);
        first.seal_pack(id).unwrap().unwrap();
        first.store.flush_session(id).unwrap();
    }
    // A fresh daemon of another build: only a kept trust can spare it the whole log.
    let hub = hub_in(&sessions, crate::config::StoreMode::Local);
    let meta = hub.store.load(id).unwrap().unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(id.to_owned(), session.clone());
    let store = hub.pack_store(id).unwrap();
    let unchanged_before = pack_counters::PACKS_UNCHANGED.load(Relaxed);
    let measure = |label: &str, rounds: u64, grow: bool| {
        let (cpu0, bytes0) =
            (pack_counters::thread_cpu_us(), pack_counters::RENDERED_BYTES.load(Relaxed));
        let wall = std::time::Instant::now();
        for round in 0..rounds {
            if grow {
                append(&hub, &session, records + 1_000 + round, 1);
            }
            if label.starts_with("seal") {
                // The pack-grow thread's wake: seal what the chat holds.
                hub.seal_pack(id).unwrap();
                continue;
            }
            let through = session.read_meta(|m| m.last_seq);
            let work = root.path().join(format!("{label}-{round}"));
            hub.pack_through(&session, through, &store, &work).unwrap();
        }
        let cpu_ms = (pack_counters::thread_cpu_us() - cpu0) as f64 / 1000.0 / rounds as f64;
        let bytes = (pack_counters::RENDERED_BYTES.load(Relaxed) - bytes0) / rounds;
        let wall_ms = wall.elapsed().as_secs_f64() * 1000.0 / rounds as f64;
        println!(
            "BENCH reuse={} {label}: {cpu_ms:.1} cpu ms/pack, {wall_ms:.1} wall ms/pack, {bytes} bytes rendered/pack",
            pack_reuse()
        );
    };
    // A first pack in this daemon: the kept trust, or the whole log.
    measure("first", 1, false);
    measure("unchanged", rounds, false);
    measure("seal-unchanged", rounds, false);
    measure("append-one", rounds, true);
    measure("seal-after-append", 1, false);
    let raw = pack::Manifest::load(&store, id).unwrap().unwrap().raw_bytes;
    println!("BENCH log {raw} bytes, {records} records; counters {}", pack_counters::read());
    // The bench measures the whole log and the reuse it is about, or it measures nothing.
    assert!(raw > records * 1_000, "the relaunched hub packed {raw} bytes of {records} records");
    let unchanged = pack_counters::PACKS_UNCHANGED.load(Relaxed) - unchanged_before;
    if pack_reuse() {
        assert!(unchanged >= 2 * rounds, "{unchanged} unchanged packs of {}", 2 * rounds);
    } else {
        assert_eq!(unchanged, 0);
    }
}
