//! A turn acpmux ends on its own says why in the next prompt the agent reads (`cut_cause.rs`), and
//! every hub `session/cancel` that is not the person's records its cause (the detector below).

use super::*;
use crate::hub::cut_cause;
use crate::store::{LocalStore, META_SCHEMA, SessionMeta};

fn hub(sessions: &Path) -> Arc<Hub> {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg, Box::new(LocalStore::new(sessions.to_owned(), 8 << 20).unwrap()))
}

fn chat(hub: &Hub) -> Arc<Session> {
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": "c1", "name": "c1", "harness": "fake", "cwd": "/w",
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    hub.make_session(meta)
}

fn prompt(text: &str) -> Value {
    json!({"sessionId": "c1", "prompt": [{"type": "text", "text": text}]})
}

fn texts(params: &Value) -> Vec<String> {
    params["prompt"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|b| b["text"].as_str().map(str::to_owned))
        .collect()
}

/// Every cause acpmux records: the note names it, says it was not the person, and never says
/// "user" or tells the agent to wait.
#[test]
fn each_cause_names_itself_and_never_the_user() {
    for cause in [
        cut_cause::api_error("429 model pool exhausted"),
        cut_cause::api_error(""),
        cut_cause::stalled(180_000),
        cut_cause::remote_floor("Web turn over its budget"),
    ] {
        let note = cut_cause::note(&cause);
        assert!(note.contains(&cause), "{note}");
        assert!(note.contains("not from the person"), "{note}");
        assert!(note.contains("no one asked you to stop or to wait"), "{note}");
        assert!(!note.to_lowercase().contains("user"), "{note}");
    }
    assert!(cut_cause::api_error("429 model pool exhausted").contains("429 model pool exhausted"));
    assert!(cut_cause::stalled(180_000).contains("180 s"));
}

/// An API error's cut: the next prompt carries the note after its words, once.
#[test]
fn the_next_prompt_after_an_api_error_says_so_once() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = hub(tmp.path());
    let session = chat(&hub);
    cut_cause::set(&session, cut_cause::api_error("429 model pool exhausted"));
    let mut first = prompt("go on");
    cut_cause::add_note(&session, &mut first);
    let said = texts(&first);
    assert_eq!(said.len(), 2, "{said:?}");
    assert_eq!(said[0], "go on");
    assert!(said[1].contains("(HTTP 429) (its words: \"429 model pool exhausted\")"), "{said:?}");
    let mut second = prompt("next");
    cut_cause::add_note(&session, &mut second);
    assert_eq!(texts(&second), ["next"]);
}

/// A carried turn's prompt or an empty one writes nothing to add to: the note waits for the next.
#[test]
fn a_carried_or_empty_prompt_leaves_the_note_for_the_next() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = hub(tmp.path());
    let session = chat(&hub);
    cut_cause::set(&session, cut_cause::stalled(120_000));
    let mut carried = prompt("x");
    carried["_meta"] = json!({"carried": true});
    cut_cause::add_note(&session, &mut carried);
    assert_eq!(texts(&carried), ["x"]);
    let mut empty = json!({"sessionId": "c1", "prompt": []});
    cut_cause::add_note(&session, &mut empty);
    assert_eq!(empty["prompt"], json!([]));
    let mut next = prompt("y");
    cut_cause::add_note(&session, &mut next);
    assert_eq!(texts(&next).len(), 2);
}

/// The agent's process ending mid-turn after acpmux's own cancel keeps the first cause; alone,
/// it names the exit.
#[test]
fn a_process_exit_keeps_an_earlier_cause_and_names_itself_alone() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = hub(tmp.path());
    let session = chat(&hub);
    cut_cause::set(&session, cut_cause::stalled(120_000));
    cut_cause::set_unless_said(&session, cut_cause::harness_exited(Some(1), None));
    let mut first = prompt("a");
    cut_cause::add_note(&session, &mut first);
    assert!(texts(&first)[1].contains("no sign of work for 120 s"), "{:?}", texts(&first));
    cut_cause::set_unless_said(&session, cut_cause::harness_exited(Some(137), None));
    let mut second = prompt("b");
    cut_cause::add_note(&session, &mut second);
    let said = texts(&second);
    assert!(said[1].contains("process ending on its own mid-turn (exit code 137"), "{said:?}");
    assert!(!said[1].contains("429"), "{said:?}");
}

/// The person's Stop after acpmux's: the newest stop is theirs, so its text stays as it is.
#[test]
fn the_persons_stop_drops_a_cause_not_said_yet() {
    let tmp = tempfile::tempdir().unwrap();
    let hub = hub(tmp.path());
    let session = chat(&hub);
    cut_cause::set(&session, cut_cause::remote_floor("policy"));
    cut_cause::clear(&session);
    let mut next = prompt("hi");
    cut_cause::add_note(&session, &mut next);
    assert_eq!(texts(&next), ["hi"]);
}

/// The detector: every hub file that writes a `session/cancel` to an agent either records the
/// cause (`cut_cause::set`) or is one of the person's own stops. A new cancel site for an API
/// error, a stall or a policy fails here until it says why, so the agent never reads Claude
/// Code's "interrupted by user" as the person's order.
#[test]
fn every_cancel_acpmux_makes_on_its_own_records_its_cause() {
    // The person's stops: Stop (`cancel.rs`, whose `cancel_matching` clears a cause) and closing
    // a chat (`turns/close.rs`).
    const PERSONS: &[&str] = &["cancel.rs", "turns/close.rs"];
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/hub");
    let mut files = Vec::new();
    let mut dirs = vec![root.clone()];
    while let Some(dir) = dirs.pop() {
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                dirs.push(path);
            } else if path.extension().is_some_and(|e| e == "rs") {
                files.push(path);
            }
        }
    }
    let mut checked = 0;
    let mut unsaid = Vec::new();
    for path in files {
        let rel = path.strip_prefix(&root).unwrap().to_string_lossy().replace('\\', "/");
        if rel.ends_with("_tests.rs") || rel.contains("tests/") || rel == "cut_cause.rs" {
            continue;
        }
        let src = std::fs::read_to_string(&path).unwrap();
        if !src.contains("method::SESSION_CANCEL") {
            continue;
        }
        checked += 1;
        if !PERSONS.contains(&rel.as_str()) && !src.contains("cut_cause::set(") {
            unsaid.push(rel);
        }
    }
    assert!(checked >= 6, "the scan found {checked} cancel sites: it lost its way");
    assert!(
        unsaid.is_empty(),
        "these hub files cancel a turn without saying why (cut_cause::set): {unsaid:?}"
    );
}
