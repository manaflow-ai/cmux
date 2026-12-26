//! Snapshots held back from the log (`store/deferred.rs`).

use super::*;
use serde_json::json;

fn update(update: Value) -> Value {
    json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "a", "update": update}})
}

fn snapshot(id: &str, text: &str) -> Value {
    update(json!({
        "sessionUpdate": "tool_call_update", "toolCallId": id,
        "_meta": {"terminal_output_delta": {"data": "x"}},
        "content": [{"type": "content", "content": {"type": "text", "text": text}}],
    }))
}

fn start(id: &str) -> Value {
    update(
        json!({"sessionUpdate": "tool_call", "toolCallId": id, "title": "cargo test", "kind": "execute", "status": "in_progress"}),
    )
}

/// The log as `Hub::append_at_locked` writes it: for each record, the held ones it makes due, then
/// it (or its stub).
fn log(records: &[(&str, &str, Value, u64)]) -> Vec<(String, Value)> {
    let mut deferral = Deferral::default();
    let mut out = Vec::new();
    for (dir, kind, msg, at) in records {
        let keep = deferral.keep(dir, kind, msg, *at, true);
        out.extend(keep.before.into_iter().map(|(k, m)| (k.to_owned(), m)));
        out.push(((*kind).to_owned(), keep.stored.unwrap_or_else(|| msg.clone())));
    }
    out
}

fn content(msg: &Value) -> Option<&Value> {
    msg.pointer("/params/update/content")
}

/// Each call's content as a reader that folds the log in order ends it: content replaces.
fn contents(log: &[(String, Value)]) -> BTreeMap<String, Value> {
    let mut out = BTreeMap::new();
    for (_, msg) in log {
        if let (Some(id), Some(c)) =
            (msg.pointer("/params/update/toolCallId").and_then(Value::as_str), content(msg))
        {
            out.insert(id.to_owned(), c.clone());
        }
    }
    out
}

/// A call's increments past [`DELTA_BUDGET`] are left out of what is stored, noted; its content,
/// a held snapshot's stub, and the next call's budget are untouched.
#[test]
fn increments_past_the_budget_are_left_out_and_noted() {
    let piece = "o".repeat(1000);
    let delta = |id: &str, content: Option<&str>| {
        let mut u = json!({"sessionUpdate": "tool_call_update", "toolCallId": id, "_meta": {"terminal_output_delta": {"data": piece}}});
        if let Some(text) = content {
            u["content"] = json!([{"type": "content", "content": {"type": "text", "text": text}}]);
        }
        update(u)
    };
    let mut deferral = Deferral::default();
    let _ = deferral.keep("in", "tool_call", &start("c"), 0, true);
    let fits = DELTA_BUDGET / 1000;
    for _ in 0..fits {
        assert_eq!(deferral.trim_delta("tool_call_update", &delta("c", None), None), None);
    }
    let past = deferral.trim_delta("tool_call_update", &delta("c", Some("out")), None).unwrap();
    assert!(past.pointer("/params/update/_meta/terminal_output_delta").is_none());
    assert_eq!(past.pointer("/params/update/_meta/acpmux/droppedOutputDelta"), Some(&json!(1000)));
    assert_eq!(content(&past), content(&delta("c", Some("out"))));
    // A stub keeps its note of the held content beside the new one.
    let stub = without_content(&delta("c", Some("out"))).unwrap();
    let trimmed =
        deferral.trim_delta("tool_call_update", &delta("c", Some("out")), Some(stub)).unwrap();
    assert!(trimmed.pointer("/params/update/_meta/acpmux/droppedOutputDelta").is_some());
    assert!(trimmed.pointer("/params/update/content").is_none());
    assert!(
        trimmed
            .pointer(&format!("/params/update/_meta/acpmux/{}", super::super::superseded::NOTE))
            .is_some()
    );
    // The id's next start is a new call with a new budget.
    let _ = deferral.keep("in", "tool_call", &start("c"), 1, true);
    assert_eq!(deferral.trim_delta("tool_call_update", &delta("c", None), None), None);
}

#[test]
fn a_running_commands_snapshots_are_stubbed_and_its_newest_stored_before_the_answer() {
    let records = vec![
        ("in", "tool_call", start("c"), 0),
        ("in", "tool_call_update", snapshot("c", "aaaa"), 10),
        ("in", "tool_call_update", snapshot("c", "aaaab"), 20),
        ("in", "tool_call_update", snapshot("c", "aaaabc"), 30),
        (
            "in",
            "tool_call_update",
            update(
                json!({"sessionUpdate": "tool_call_update", "toolCallId": "c", "status": "completed", "rawOutput": {"exit_code": 0}}),
            ),
            40,
        ),
        ("mux", "turn_result", json!({"status": "completed"}), 50),
    ];
    let log = log(&records);
    // The first snapshot is held (it is within MAX_AGE_MS of the call's start), then replaced.
    let stubs = log
        .iter()
        .filter(|(_, m)| m.pointer("/params/update/_meta/acpmux/supersededContent").is_some())
        .count();
    assert_eq!(stubs, 3, "{log:#?}");
    // The newest one is stored once, just before the end that carries no content.
    let late: Vec<_> = log.iter().filter(|(_, m)| content(m).is_some()).collect();
    assert_eq!(late.len(), 1, "{log:#?}");
    assert_eq!(log[log.len() - 3].1, {
        let mut m = snapshot("c", "aaaabc");
        m["params"]["update"].as_object_mut().unwrap().remove("_meta");
        m
    });
    assert_eq!(
        contents(&log),
        contents(
            &records.iter().map(|(_, k, m, _)| (k.to_string(), m.clone())).collect::<Vec<_>>()
        )
    );
    // The stub keeps every increment.
    let deltas = log
        .iter()
        .filter(|(_, m)| m.pointer("/params/update/_meta/terminal_output_delta").is_some())
        .count();
    assert_eq!(deltas, 3);
}

#[test]
fn a_snapshot_twice_the_last_stored_or_old_is_stored_whole() {
    let mut deferral = Deferral::default();
    let _ = deferral.keep("in", "tool_call", &start("c"), 0, true);
    let at = MAX_AGE_MS;
    let first = deferral.keep("in", "tool_call_update", &snapshot("c", "aaaa"), at, true);
    assert!(first.stored.is_none(), "old: stored whole");
    let thin = deferral.keep("in", "tool_call_update", &snapshot("c", "aaaabbb"), at + 1, true);
    assert!(thin.stored.is_some(), "under twice: held");
    let grown = deferral.keep("in", "tool_call_update", &snapshot("c", "aaaabbbb"), at + 2, true);
    assert!(grown.stored.is_none() && grown.before.is_empty(), "twice: stored, the held one moot");
}

#[test]
fn an_update_that_carries_more_than_output_is_never_held() {
    let mut deferral = Deferral::default();
    let _ = deferral.keep("in", "tool_call", &start("c"), 0, true);
    let mut titled = snapshot("c", "a");
    titled["params"]["update"]["title"] = json!("retitled");
    assert!(deferral.keep("in", "tool_call_update", &titled, 1, true).stored.is_none());
    let mut diff = snapshot("c", "a");
    diff["params"]["update"]["content"] =
        json!([{"type": "diff", "path": "a", "oldText": "", "newText": "b"}]);
    assert!(deferral.keep("in", "tool_call_update", &diff, 2, true).stored.is_none());
    let mut subagent = snapshot("c", "a");
    subagent["params"]["_meta"] = json!({"codex": {"subagent": "x"}});
    assert!(deferral.keep("in", "tool_call_update", &subagent, 3, true).stored.is_none());
    let ending = {
        let mut m = snapshot("c", "a");
        m["params"]["update"]["status"] = json!("completed");
        m
    };
    assert!(deferral.keep("in", "tool_call_update", &ending, 4, true).stored.is_none());
    // A copy (a fork's) is never held.
    let _ = deferral.keep("in", "tool_call", &start("d"), 0, true);
    assert!(
        deferral.keep("in", "tool_call_update", &snapshot("d", "a"), 1, false).stored.is_none()
    );
}

#[test]
fn a_status_after_the_held_snapshot_is_not_undone_by_it() {
    let mut held = snapshot("c", "a");
    held["params"]["update"]["status"] = json!("pending");
    let records = vec![
        ("in", "tool_call", start("c"), 0),
        ("in", "tool_call_update", held, 1),
        (
            "in",
            "tool_call_update",
            update(
                json!({"sessionUpdate": "tool_call_update", "toolCallId": "c", "status": "in_progress"}),
            ),
            2,
        ),
        ("mux", "status", json!({"status": "idle"}), 3),
    ];
    let log = log(&records);
    let statuses: Vec<_> =
        log.iter().filter_map(|(_, m)| m.pointer("/params/update/status")).collect();
    assert_eq!(statuses, vec!["in_progress", "pending", "in_progress"], "{log:#?}");
    assert_eq!(content(&log[3].1), content(&snapshot("c", "a")));
}

#[test]
fn a_prompt_or_a_reused_call_id_stores_what_is_held_first() {
    let records = vec![
        ("in", "tool_call", start("0"), 0),
        ("in", "tool_call_update", snapshot("0", "first prompt"), 1),
        ("mux", "user_message", json!({"text": "again"}), 2),
        ("in", "tool_call", start("0"), 3),
        ("in", "tool_call_update", snapshot("0", "second prompt"), 4),
        ("in", "tool_call", start("0"), 5),
    ];
    let log = log(&records);
    let kinds: Vec<_> = log.iter().map(|(k, m)| (k.as_str(), content(m).is_some())).collect();
    assert_eq!(
        kinds,
        vec![
            ("tool_call", false),
            ("tool_call_update", false),
            ("tool_call_update", true),
            ("user_message", false),
            ("tool_call", false),
            ("tool_call_update", false),
            ("tool_call_update", true),
            ("tool_call", false),
        ]
    );
}

#[test]
fn a_turn_diff_is_stored_whole_once_per_turn() {
    let diff = |turn: &str, text: &str| json!({"jsonrpc": "2.0", "method": DIFF_KIND, "params": {"method": "turn/diff/updated", "params": {"turnId": turn, "diff": text}}});
    let records = vec![
        ("in", DIFF_KIND, diff("t1", "a"), 0),
        ("in", DIFF_KIND, diff("t1", "ab"), 1),
        ("in", DIFF_KIND, diff("t2", "c"), 2),
        ("mux", "turn_result", json!({}), 3),
    ];
    let log = log(&records);
    let whole: Vec<_> = log
        .iter()
        .filter_map(|(_, m)| m.pointer("/params/params/diff").and_then(Value::as_str))
        .collect();
    assert_eq!(whole, vec!["ab", "c"], "{log:#?}");
    assert_eq!(log.len(), 6);
    assert_eq!(log[0].1["params"][DIFF_NOTE], 1);
}

/// The PR's Performance table: each chat log under `ACPMUX_DEFERRAL_LOGS` (session folders,
/// `:`-separated) as this module would have stored it, and whether its transcript replays the same
/// at every record that is not the agent's stream and at the end. Run with
/// `ACPMUX_DEFERRAL_LOGS=... cargo test -p acpmux --release --lib -- --ignored --nocapture deferral_perf`.
#[test]
#[ignore = "a measurement, not a check"]
fn deferral_perf() {
    use crate::transcript::Transcript;
    let Ok(dirs) = std::env::var("ACPMUX_DEFERRAL_LOGS") else { return };
    let size = |r: &EventRecord| serde_json::to_string(r).unwrap().len() + 1;
    let apply =
        |t: &mut Transcript, r: &EventRecord| t.apply_event(&serde_json::to_value(r).unwrap());
    for dir in dirs.split(':') {
        let mut files: Vec<_> = std::fs::read_dir(Path::new(dir).join("events"))
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|x| x == "ndjson"))
            .collect();
        files.sort();
        let mut deferral = Deferral::default();
        let (mut sent, mut kept) = (Transcript::default(), Transcript::default());
        // Bytes in and out, all and `tool_call_update` alone.
        let (mut bytes, mut tcu) = ([0usize; 2], [0usize; 2]);
        let (mut seq, mut calls, mut prompts, mut checks, mut differ) =
            (0u64, BTreeSet::new(), 0, 0, 0);
        let store = |r: EventRecord, side: usize, bytes: &mut [usize; 2], tcu: &mut [usize; 2]| {
            bytes[side] += size(&r);
            if r.kind == "tool_call_update" {
                tcu[side] += size(&r);
            }
            r
        };
        for file in files {
            for line in BufReader::new(File::open(file).unwrap()).lines() {
                let Ok(rec) = serde_json::from_str::<EventRecord>(&line.unwrap()) else { continue };
                if let Some(id) =
                    rec.msg.pointer("/params/update/toolCallId").and_then(Value::as_str)
                {
                    calls.insert(id.to_owned());
                }
                prompts += usize::from(rec.kind == "user_message" && rec.dir == "mux");
                let keep = deferral.keep(&rec.dir, &rec.kind, &rec.msg, rec.at, true);
                let mut out: Vec<EventRecord> = keep
                    .before
                    .into_iter()
                    .map(|(kind, msg)| EventRecord {
                        seq: 0,
                        at: rec.at,
                        dir: "in".into(),
                        kind: kind.into(),
                        msg,
                        host_seq: None,
                    })
                    .collect();
                let late = out.len();
                out.push(EventRecord {
                    msg: keep.stored.unwrap_or_else(|| rec.msg.clone()),
                    ..rec.clone()
                });
                for (i, mut r) in out.into_iter().enumerate() {
                    seq += 1;
                    r.seq = seq;
                    if i == late {
                        if !streams(&rec.dir, &rec.kind, &rec.msg) {
                            checks += 1;
                            differ += usize::from(sent.items != kept.items);
                        }
                        apply(
                            &mut sent,
                            &store(EventRecord { seq, ..rec.clone() }, 0, &mut bytes, &mut tcu),
                        );
                    }
                    apply(&mut kept, &store(r, 1, &mut bytes, &mut tcu));
                }
            }
        }
        for (kind, msg) in deferral.take_all() {
            seq += 1;
            let r = EventRecord {
                seq,
                at: 0,
                dir: "in".into(),
                kind: kind.into(),
                msg,
                host_seq: None,
            };
            apply(&mut kept, &store(r, 1, &mut bytes, &mut tcu));
        }
        let same_end = sent.items == kept.items;
        let mb = |b: usize| b as f64 / 1e6;
        let (n, p) = (calls.len().max(1) as f64, prompts.max(1) as f64);
        println!(
            "{dir}: log {:.1} -> {:.1} MB ({:+.0}%), tool_call_update {:.1} -> {:.1} MB, per call {:.1} -> {:.1} KB, per prompt {:.2} -> {:.2} MB; transcript differs at {differ} of {checks} checkpoints, same at end: {same_end}",
            mb(bytes[0]),
            mb(bytes[1]),
            100.0 * (mb(bytes[1]) - mb(bytes[0])) / mb(bytes[0]),
            mb(tcu[0]),
            mb(tcu[1]),
            tcu[0] as f64 / n / 1e3,
            tcu[1] as f64 / n / 1e3,
            mb(bytes[0]) / p,
            mb(bytes[1]) / p,
        );
    }
}

#[test]
fn a_snapshot_past_the_memory_caps_is_stored_whole() {
    let mut deferral = Deferral::default();
    let _ = deferral.keep("in", "tool_call", &start("big"), 0, true);
    let big = "o".repeat(MAX_HELD_BYTES + 1);
    assert!(
        deferral.keep("in", "tool_call_update", &snapshot("big", &big), 1, true).stored.is_none()
    );
    // Calls running side by side hold at most MAX_HELD_TOTAL between them.
    let part = "o".repeat(MAX_HELD_BYTES);
    let mut held = 0;
    for n in 0..16 {
        let id = format!("c{n}");
        let _ = deferral.keep("in", "tool_call", &start(&id), 0, true);
        held += usize::from(
            deferral
                .keep("in", "tool_call_update", &snapshot(&id, &part), 1, true)
                .stored
                .is_some(),
        );
    }
    assert_eq!(held, MAX_HELD_TOTAL / MAX_HELD_BYTES);
}

#[test]
fn records_the_store_refused_go_first_in_order() {
    let mut deferral = Deferral::default();
    let _ = deferral.keep("in", "tool_call", &start("a"), 0, true);
    let _ = deferral.keep("in", "tool_call", &start("b"), 0, true);
    let _ = deferral.keep("in", "tool_call_update", &snapshot("a", "a's"), 1, true);
    let _ = deferral.keep("in", "tool_call_update", &snapshot("b", "b's"), 1, true);
    // A status makes both due, and the store refuses them.
    let status = json!({"status": "idle"});
    let due = deferral.keep("mux", "status", &status, 2, true).before;
    assert_eq!(due.len(), 2);
    deferral.retry(due.clone());
    // The next record stores them first, in order, even the one it replaces.
    let of =
        |id: &str| due.iter().find(|(_, m)| m["params"]["update"]["toolCallId"] == id).cloned();
    let newer = snapshot("a", "a's newer");
    let next = deferral.keep("in", "tool_call_update", &newer, 3, true);
    assert_eq!(next.before, due);
    // Refused again, while the record after them is stored: the one it replaces is dropped.
    deferral.retry(next.before);
    deferral.stored("in", "tool_call_update", &newer);
    let last = deferral.keep("in", "tool_call_update", &snapshot("b", "b's newer"), 4, true);
    assert_eq!(last.before, vec![of("b").unwrap()]);
    // A fork copies what is held without taking it.
    let _ = deferral.keep("in", "tool_call_update", &snapshot("a", "newest"), 5, true);
    assert_eq!(deferral.pending().len(), 2, "a's newest and b's newer");
    assert_eq!(deferral.take_all().len(), 2);
}

#[test]
fn a_refused_record_is_dropped_once_a_record_that_replaces_it_is_stored() {
    let late = |text: &str| {
        let mut m = snapshot("c", text);
        m["params"]["update"].as_object_mut().unwrap().remove("_meta");
        ("tool_call_update", m)
    };
    let mut deferral = Deferral::default();
    // Its call id's next start, stored: the late output would read as the new call's.
    deferral.retry(vec![late("old")]);
    deferral.stored("in", "tool_call", &start("c"));
    assert!(deferral.take_all().is_empty());
    // Another call's start leaves it.
    deferral.retry(vec![late("old")]);
    deferral.stored("in", "tool_call", &start("d"));
    assert_eq!(deferral.take_all().len(), 1);
    // A newer update of its call with content replaces it; one without content does not.
    deferral.retry(vec![late("A")]);
    let status = update(
        json!({"sessionUpdate": "tool_call_update", "toolCallId": "c", "status": "completed"}),
    );
    deferral.stored("in", "tool_call_update", &status);
    assert_eq!(deferral.take_all().len(), 1);
    deferral.retry(vec![late("A")]);
    deferral.stored("in", "tool_call_update", &snapshot("c", "B"));
    assert!(deferral.take_all().is_empty());
    // Until it is stored, a record that would replace it changes nothing: it goes first.
    deferral.retry(vec![late("A")]);
    let keep = deferral.keep("in", "tool_call_update", &snapshot("c", "B"), 1, false);
    assert_eq!(keep.before, vec![late("A")]);
}

fn diff(turn: &str, text: &str) -> Value {
    json!({"jsonrpc": "2.0", "method": DIFF_KIND, "params": {"method": "turn/diff/updated", "params": {"turnId": turn, "diff": text}}})
}

/// A held body's file is a numbered slot its call or turn keeps while it holds a body: the same
/// as sent and as stored late, the lowest free one for another call or turn, used again once it
/// settles, and never a path. With `MAX_HELD_FILES` taken there is none for one more.
#[test]
fn a_held_bodys_slot_is_a_small_number_its_call_or_turn_keeps() {
    let mut deferral = Deferral::default();
    let sent = snapshot("c", "aaaa");
    assert_eq!(deferral.slot(UPDATE_KIND, &sent).as_deref(), Some("0"));
    assert_eq!(deferral.slot(UPDATE_KIND, &late(sent.clone())).as_deref(), Some("0"));
    assert_eq!(deferral.slot(UPDATE_KIND, &snapshot("c", "aaaabbbb")).as_deref(), Some("0"));
    assert_eq!(deferral.slot(UPDATE_KIND, &snapshot("d", "aaaa")).as_deref(), Some("1"));
    let mut subagents = sent.clone();
    subagents["params"]["_meta"] = json!({"acpmux": {"subagent": "x"}});
    let other = deferral.slot(UPDATE_KIND, &subagents);
    assert_eq!(other.as_deref(), Some("2"), "another owner's call");
    assert_eq!(deferral.slot(UPDATE_KIND, &late(subagents.clone())), other);
    assert_eq!(deferral.slot(DIFF_KIND, &diff("t1", "a")).as_deref(), Some("3"));
    assert_eq!(deferral.slot(DIFF_KIND, &diff("t1", "ab")).as_deref(), Some("3"));
    assert_eq!(deferral.slot(DIFF_KIND, &diff("t2", "a")).as_deref(), Some("4"));
    assert!(deferral.slot("status", &json!({"status": "idle"})).is_none());
    // Nothing holds a body of these: every slot settles, and the lowest is used again.
    assert_eq!(deferral.settled(), ["0", "1", "2", "3", "4"]);
    assert_eq!(deferral.slot(UPDATE_KIND, &snapshot("e", "a")).as_deref(), Some("0"));
    for n in 1..MAX_HELD_FILES {
        let name = deferral.slot(UPDATE_KIND, &snapshot(&format!("call-{n}"), "a")).unwrap();
        assert!(is_slot(&name), "{name}");
        assert_eq!(slot_index(&name), u32::try_from(n).ok(), "{name}");
    }
    assert!(deferral.slot(UPDATE_KIND, &snapshot("one-more", "a")).is_none());
    assert_eq!(deferral.slot(UPDATE_KIND, &snapshot("e", "ab")).as_deref(), Some("0"), "its own");
    for bad in ["", "../parked", "ABCDEF", "12.json", "0a/0b", "123456789"] {
        assert!(!is_slot(bad), "{bad}");
    }
    assert_eq!(slot_index("ff"), Some(255));
    assert_eq!(slot_index("00ff"), None, "not as a slot is named");
}

/// The files to remove are those of bodies it holds no more: stored, replaced or waiting for
/// nothing; one waiting to be stored again stays.
#[test]
fn a_written_slot_settles_once_nothing_holds_its_body() {
    let mut deferral = Deferral::default();
    assert!(deferral.settled().is_empty());
    let _ = deferral.keep("in", "tool_call", &start("c"), 0, true);
    let held = deferral.keep("in", UPDATE_KIND, &snapshot("c", "a"), 1, true);
    assert!(held.stored.is_some());
    let call = deferral.slot(UPDATE_KIND, &snapshot("c", "a")).unwrap();
    assert!(deferral.settled().is_empty(), "still held");
    let newer = deferral.keep("in", UPDATE_KIND, &snapshot("c", "ab"), 2, true);
    assert!(newer.stored.is_some());
    assert!(deferral.settled().is_empty(), "the same slot holds the newer one");
    let due = deferral.keep("mux", "status", &json!({"status": "idle"}), 3, true).before;
    assert_eq!(due.len(), 1);
    deferral.retry(due);
    assert!(deferral.settled().is_empty(), "waiting to be stored again");
    assert_eq!(deferral.take_all().len(), 1);
    assert_eq!(deferral.settled(), vec![call]);
    assert!(deferral.settled().is_empty(), "named once");
    // A held diff, made due by the turn's end.
    assert!(deferral.keep("in", DIFF_KIND, &diff("t1", "a"), 4, true).stored.is_some());
    let turn = deferral.slot(DIFF_KIND, &diff("t1", "a")).unwrap();
    assert!(deferral.settled().is_empty());
    let end = deferral.keep("mux", "turn_result", &json!({}), 5, true);
    assert_eq!(end.before.len(), 1);
    assert_eq!(deferral.settled(), vec![turn]);
    // A newer update with content replaces a held one: its slot settles at once.
    let _ = deferral.keep("in", "tool_call", &start("d"), 6, true);
    assert!(deferral.keep("in", UPDATE_KIND, &snapshot("d", "a"), 7, true).stored.is_some());
    let other = deferral.slot(UPDATE_KIND, &snapshot("d", "a")).unwrap();
    let mut ended = snapshot("d", "ab");
    ended["params"]["update"]["status"] = json!("completed");
    let whole = deferral.keep("in", UPDATE_KIND, &ended, 8, true);
    assert!(whole.stored.is_none() && whole.before.is_empty());
    assert_eq!(deferral.settled(), vec![other]);
}

/// A diff's stub (its turn, without its `diff`) replaces nothing: the log a restart reads holds the
/// stubs of the very diffs it looks for. A whole diff of the turn does.
#[test]
fn a_diff_stub_does_not_replace_a_held_diff() {
    let held = diff("t1", "a");
    let mut stub = diff("t1", "ab");
    stub["params"]["params"].as_object_mut().unwrap().remove("diff");
    assert!(!supersedes("in", DIFF_KIND, &stub, DIFF_KIND, &held));
    assert!(supersedes("in", DIFF_KIND, &diff("t1", "ab"), DIFF_KIND, &held));
    assert!(!supersedes("in", DIFF_KIND, &diff("t2", "ab"), DIFF_KIND, &held));
    // An update's stub replaces nothing either; its late body does.
    let late_body = late(snapshot("c", "a"));
    let mut update_stub = snapshot("c", "ab");
    update_stub["params"]["update"].as_object_mut().unwrap().remove("content");
    assert!(!supersedes("in", UPDATE_KIND, &update_stub, UPDATE_KIND, &late_body));
    assert!(supersedes("in", UPDATE_KIND, &late_body, UPDATE_KIND, &late(snapshot("c", "0"))));
}

/// What a killed run left beside the log is stored unless the log replaced it past where it was
/// written; a file that does not read as a held body in a slot is removed unread. The slots of
/// those to store stay taken until they are.
#[test]
fn held_bodies_a_killed_run_left_are_stored_unless_the_log_replaced_them() {
    let file = |slot: &str, after: u64, kind: &str, msg: &Value| {
        (slot.to_owned(), held_file(after, kind, msg).unwrap())
    };
    let a = snapshot("a", "a's");
    let b = snapshot("b", "b's");
    let t = diff("t1", "x");
    let mut other_version = held_file(2, UPDATE_KIND, &snapshot("e", "e's")).unwrap();
    other_version = String::from_utf8(other_version).unwrap().replace("\"v\":1", "\"v\":9").into();
    let files = vec![
        file("0", 5, UPDATE_KIND, &a),
        file("1", 3, UPDATE_KIND, &b),
        file("2", 4, DIFF_KIND, &t),
        ("3".to_owned(), b"not json".to_vec()),
        // A name no slot has.
        file("0123", 1, UPDATE_KIND, &a),
        ("4".to_owned(), other_version),
        // A record never held.
        file("5", 1, "status", &json!({"status": "idle"})),
    ];
    let mut back = HeldBack::read(files);
    assert_eq!(back.unread, ["3", "0123", "4", "5"]);
    assert_eq!(back.after(), Some(3));
    let record = |seq: u64, kind: &str, msg: Value| EventRecord {
        seq,
        at: seq,
        dir: "in".into(),
        kind: kind.into(),
        msg,
        host_seq: None,
    };
    let mut b_stub = b.clone();
    b_stub["params"]["update"].as_object_mut().unwrap().remove("content");
    let mut t_stub = t.clone();
    t_stub["params"]["params"].as_object_mut().unwrap().remove("diff");
    // a's late body, stored before the kill at seq 4, is not past where a was written (5).
    assert!(back.saw(&record(4, UPDATE_KIND, late(a.clone()))));
    assert!(back.saw(&record(5, UPDATE_KIND, b_stub)));
    assert!(back.saw(&record(6, DIFF_KIND, t_stub)));
    // A newer whole diff of its turn replaces the held diff.
    assert!(back.saw(&record(7, DIFF_KIND, diff("t1", "xy"))));
    let (late_now, replaced) = back.into_late();
    assert_eq!(replaced, ["2"]);
    let stored: Vec<_> = late_now.iter().map(|(_, kind, msg)| (*kind, msg.clone())).collect();
    assert_eq!(
        stored,
        vec![(UPDATE_KIND, late(b)), (UPDATE_KIND, late(a.clone()))],
        "by where written"
    );
    let mut deferral = Deferral::default();
    for (slot, kind, msg) in &late_now {
        deferral.adopt(slot, kind, msg);
    }
    assert_eq!(deferral.slot(UPDATE_KIND, &snapshot("n", "n's")).as_deref(), Some("2"));
    assert_eq!(deferral.slot(UPDATE_KIND, &a).as_deref(), Some("0"), "a's own, until stored");
}

#[test]
fn has_pending_cleanup_tracks_retry_and_written_slots() {
    let mut d = Deferral::default();
    assert!(!d.has_pending_cleanup());

    let msg = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": "call-1",
                "content": [{"type": "text", "text": "hello"}]
            }
        }
    });
    let slot = d.slot(Deferral::UPDATE_KIND, &msg);
    assert!(slot.is_some());
    assert!(d.has_pending_cleanup());
    let _ = d.settled();
    assert!(!d.has_pending_cleanup());

    d.retry(vec![(Deferral::UPDATE_KIND, msg.clone())]);
    assert!(d.has_pending_cleanup());
    d.stored("in", Deferral::UPDATE_KIND, &msg);
    assert!(!d.has_pending_cleanup());
}

#[test]
#[ignore = "Wave 30 benchmark: log_deferral 3-lock vs 1-lock chunk hot path"]
fn bench_wave30_log_deferral_chunk_locks() {
    let deferral = std::sync::Mutex::new(Deferral::default());
    let msg = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "messageId": "m1",
                "content": {"type": "text", "text": "hello"}
            }
        }
    });
    let n = 100_000_u64;
    let t0 = std::time::Instant::now();
    for i in 0..n {
        let mut keep = deferral.lock().unwrap().keep("in", "agent_message_chunk", &msg, i, true);
        keep.stored =
            deferral.lock().unwrap().trim_delta("agent_message_chunk", &msg, keep.stored.take());
        let mut d = deferral.lock().unwrap();
        d.stored("in", "agent_message_chunk", &msg);
        let settled = d.settled();
        std::hint::black_box((keep, settled));
    }
    let legacy_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t1 = std::time::Instant::now();
    for i in 0..n {
        let (mut keep, mut needs_cleanup) = {
            let mut d = deferral.lock().unwrap();
            let keep = d.keep("in", "agent_message_chunk", &msg, i, true);
            (keep, d.has_pending_cleanup())
        };
        if !keep.before.is_empty() || keep.stored.is_some() {
            needs_cleanup = true;
        }
        if "agent_message_chunk" == Deferral::UPDATE_KIND {
            keep.stored = deferral.lock().unwrap().trim_delta(
                "agent_message_chunk",
                &msg,
                keep.stored.take(),
            );
        }
        if needs_cleanup {
            let mut d = deferral.lock().unwrap();
            d.stored("in", "agent_message_chunk", &msg);
            let _ = d.settled();
        }
        std::hint::black_box(keep);
    }
    let new_ms = t1.elapsed().as_secs_f64() * 1000.0;

    eprintln!(
        "WAVE30_BENCH log_deferral_chunk_locks ({n} chunks): legacy_3lock={:.2}ms new_1lock={:.2}ms speedup={:.2}x",
        legacy_ms,
        new_ms,
        legacy_ms / new_ms,
    );
}
