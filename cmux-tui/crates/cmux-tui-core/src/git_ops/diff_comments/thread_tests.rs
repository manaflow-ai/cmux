use serde_json::{Map, Value, json};

use super::super::{File, save};
use super::*;

fn fields(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

fn saved(file: &mut File, key: &str, value: Value) -> String {
    let (saved, _) = save(file, "/r", key, fields(value)).unwrap();
    saved["comment"]["id"].as_str().unwrap().to_owned()
}

fn thread_change(file: &mut File, key: &str, value: Value) -> Value {
    let change = change(&fields(value)).unwrap();
    apply(file, "/r", key, change, "2026-11-24T00:00:00.000Z").unwrap().0
}

#[test]
fn a_change_is_checked() {
    let refused = |value: Value| change(&fields(value)).unwrap_err().code;
    assert_eq!(refused(json!({"id": "dc_1"})), "validation.invalid", "nothing to change");
    assert_eq!(refused(json!({"reply": "x"})), "validation.invalid", "no id");
    assert_eq!(refused(json!({"id": "dc_1", "reply": "  "})), "validation.invalid");
    assert_eq!(refused(json!({"id": "dc_1", "reply": "x", "author": "bot"})), "validation.invalid");
    assert_eq!(refused(json!({"id": "dc_1", "resolved": "yes"})), "validation.invalid");
    let long = "x".repeat(MAX_REPLY_BYTES + 1);
    assert_eq!(refused(json!({"id": "dc_1", "reply": long})), "validation.invalid");
    let ok = change(&fields(json!({"id": "dc_1", "reply": "x", "author": "agent"}))).unwrap();
    assert!(matches!(ok.reply, Some((Author::Agent, _))));
}

#[test]
fn replies_and_resolves_stay_through_a_page_save() {
    let mut file = File::default();
    let id = saved(&mut file, "k1", json!({"filePath": "a.rs", "message": "fix"}));
    let replied =
        thread_change(&mut file, "r1", json!({"id": id, "reply": "done", "author": "agent"}));
    let reply = &replied["comment"]["replies"][0];
    assert_eq!(reply["author"], "agent");
    assert!(reply["id"].as_str().unwrap().starts_with("dr_"), "{reply}");
    let resolved = thread_change(&mut file, "r2", json!({"id": id, "resolved": true}));
    assert_eq!(resolved["comment"]["resolved"], true);
    assert!(resolved["comment"]["resolvedAt"].is_string());
    // The page knows no thread: its save keeps the stored one.
    let page =
        json!({"id": id, "filePath": "a.rs", "message": "fix", "replies": [], "resolved": false});
    saved(&mut file, "k2", page);
    let kept = &file.comments[0];
    assert_eq!(kept["replies"].as_array().unwrap().len(), 1);
    assert_eq!(kept["resolved"], true);
    let reopened = thread_change(&mut file, "r3", json!({"id": id, "resolved": false}));
    assert!(reopened["comment"].get("resolvedAt").is_none(), "{reopened}");
    let missing = change(&fields(json!({"id": "nope", "resolved": true}))).unwrap();
    let error = apply(&mut file, "/r", "r4", missing, "now").unwrap_err();
    assert_eq!(error.details["reason"], "no_comment", "{error:?}");
}

#[test]
fn a_threaded_prompt_carries_only_what_the_agent_has_not_read() {
    let mut file = File::default();
    let a = saved(
        &mut file,
        "k1",
        json!({"filePath": "src/lib.rs", "startLine": 5, "endLine": 8, "message": "split",
               "submissionText": "Review comment on src/lib.rs lines 5-8:\n\nsplit\n"}),
    );
    let b = saved(
        &mut file,
        "k2",
        json!({"filePath": "src/main.rs", "startLine": 2, "endLine": 2,
                                          "lineText": "run();", "message": "handle it"}),
    );
    let ids = [a.clone(), b.clone()];
    let (text, carried) = render(&file, "/r o'ot", &ids, Some("please look")).unwrap();
    assert!(text.starts_with("Code review of /r o'ot: 2 threads across 2 files."), "{text}");
    assert!(text.contains(r"--root '/r o'\''ot'"), "{text}");
    assert!(text.contains("The reviewer's note: please look"), "{text}");
    assert!(text.contains(&format!("## Thread {a}: src/lib.rs lines 5-8 (new version)")), "{text}");
    assert!(text.contains(&format!("## Thread {b}: src/main.rs line 2")), "{text}");
    assert!(text.contains("> run();"), "{text}");
    assert_eq!(mark_sent(&mut file, &carried, "p1"), ids.to_vec());
    assert!(render(&file, "/r", &ids, None).is_none(), "all read");

    // The agent answers; that is not news for the agent.
    thread_change(&mut file, "r1", json!({"id": a, "reply": "split it", "author": "agent"}));
    assert!(render(&file, "/r", &ids, None).is_none());
    // The reviewer answers back in a and resolves b.
    thread_change(&mut file, "r2", json!({"id": a, "reply": "not yet"}));
    thread_change(&mut file, "r3", json!({"id": b, "resolved": true}));
    let (text, carried) = render(&file, "/r", &ids, None).unwrap();
    assert!(text.starts_with("Code review of /r: 2 threads across 2 files."), "{text}");
    assert!(
        text.contains("Earlier in this thread:\n- reviewer: split\n- agent: split it\n"),
        "{text}"
    );
    assert!(text.contains("New from the reviewer:\n- not yet\n"), "{text}");
    assert!(text.contains("resolved this thread; it needs no answer"), "{text}");
    mark_sent(&mut file, &carried, "p2");
    assert!(render(&file, "/r", &ids, None).is_none(), "all read again");
    let replies = file.comments.iter().find(|c| c["id"] == json!(a)).unwrap()["replies"].clone();
    assert_eq!(replies[1]["sentIn"], "p2", "{replies}");
    assert!(replies[0].get("sentIn").is_none(), "an agent's reply is never sent back");
    // A comment edited while its send was in flight stays unread.
    let c = saved(&mut file, "k3", json!({"filePath": "x.rs", "message": "one"}));
    let (_, carried) = render(&file, "/r", std::slice::from_ref(&c), None).unwrap();
    saved(&mut file, "k4", json!({"id": c, "filePath": "x.rs", "message": "two"}));
    mark_sent(&mut file, &carried, "p3");
    assert!(render(&file, "/r", &[c], None).is_some());
}

#[test]
fn a_browser_or_terminal_thread_names_its_surface_not_a_file() {
    let mut file = File::default();
    let a = saved(
        &mut file,
        "k1",
        json!({"surface": "terminal", "place": "zsh (~/w)", "quote": "error: x", "message": "why",
               "submissionText": "> **Terminal**\n> error: x\n\nwhy"}),
    );
    let b = saved(
        &mut file,
        "k2",
        json!({"surface": "browser", "place": "https://example.com/", "message": "too wide"}),
    );
    let (text, _) = render(&file, "/r", &[a.clone(), b.clone()], None).unwrap();
    assert!(text.starts_with("Code review of /r: 2 threads across 2 places."), "{text}");
    assert!(
        text.contains(&format!("## Thread {a}: terminal zsh (~/w)\n\n> **Terminal**")),
        "{text}"
    );
    assert!(
        text.contains(&format!("## Thread {b}: browser page https://example.com/\n")),
        "{text}"
    );
    assert!(text.contains("too wide"), "{text}");
    assert!(!text.contains("(no file)") && !text.contains("new version"), "{text}");
}

#[test]
fn hash_indexed_render_mark_sent_and_chase_handle_edge_cases_and_scale() {
    use super::super::chase::{drop_chase, mark_awaiting, mark_chased};

    let mut empty = File::default();
    assert!(render(&empty, "/r", &[], None).is_none());
    assert!(mark_sent(&mut empty, &[], "p0").is_empty());
    assert!(mark_chased(&mut empty, &[], 1_000).is_empty());

    let mut file = File::default();
    let mut ids = Vec::new();
    for i in 0..80usize {
        let id = saved(
            &mut file,
            &format!("k-{i}"),
            json!({
                "filePath": format!("src/mod_{}.rs", i % 10),
                "startLine": i + 1,
                "message": format!("comment {i}"),
            }),
        );
        ids.push(id);
    }
    let mut selected: Vec<String> = ids.iter().step_by(2).cloned().collect();
    selected.push(ids[0].clone());
    selected.push("nonexistent-id".to_owned());

    let (text, carried) = render(&file, "/r", &selected, Some("batch")).unwrap();
    assert_eq!(carried.len(), 40);
    assert!(text.starts_with("Code review of /r: 40 threads across 5 files."), "{text}");

    let marked = mark_sent(&mut file, &carried, "prompt-batch");
    assert_eq!(marked.len(), 40);
    assert!(render(&file, "/r", &selected, None).is_none(), "selected threads all marked sent");

    let t0 = ids[0].clone();
    let c0 = file.comments.iter_mut().find(|c| c["id"] == json!(t0)).unwrap();
    c0.insert(
        "replies".into(),
        json!([
            {"id": "r-agent", "author": "agent", "text": "fixed"},
            {"id": "r-old", "author": "reviewer", "text": "old note", "sentIn": "p0"},
            {"id": "r-new-1", "author": "reviewer", "text": "follow up 1"},
            {"id": "r-new-2", "author": "reviewer", "text": "follow up 2"},
        ]),
    );
    let (reply_text, reply_carried) = render(&file, "/r", std::slice::from_ref(&t0), None).unwrap();
    assert!(
        reply_text.contains(
            "Earlier in this thread:\n- reviewer: comment 0\n- agent: fixed\n- reviewer: old note\n"
        ),
        "{reply_text}"
    );
    assert!(
        reply_text.contains("New from the reviewer:\n- follow up 1\n- follow up 2\n"),
        "{reply_text}"
    );
    assert_eq!(reply_carried[0].unread.replies, vec!["r-new-1", "r-new-2"]);
    let marked_replies = mark_sent(&mut file, &reply_carried, "prompt-replies");
    assert_eq!(marked_replies, vec![t0.clone()]);
    assert!(render(&file, "/r", std::slice::from_ref(&t0), None).is_none());

    mark_awaiting(&mut file, &selected, "sess-1", Some("phone-1"), 10_000);
    assert!(mark_chased(&mut file, &selected, 20_000).is_empty());
    assert!(mark_chased(&mut file, &selected, 30_000).is_empty());
    let stalled = mark_chased(&mut file, &selected, 40_000);
    assert_eq!(stalled.len(), 40);
    drop_chase(&mut file, &selected);
    assert!(mark_chased(&mut file, &selected, 50_000).is_empty());
}
