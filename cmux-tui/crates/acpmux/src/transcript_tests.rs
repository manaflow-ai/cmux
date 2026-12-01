//! A steer that lands as its turn ends (`hub/steer_end.rs`): the hub logs it as a steer
//! `user_message`, the agent answers `STEER_NO_TURN`, and the hub runs it as the next
//! prompt, logging a second `user_message` with the same `promptId` and no `steer`.
//! The transcript shows that prompt once, live, replayed, and across forward pages.

use super::*;
use serde_json::json;

const SID: &str = "s1";

/// The records the hub logs for prompt "go" (turn t1), a steer "also this" (p2) that
/// lands as t1 ends, and its run as the next prompt (turn t2), from `seq` 10.
fn steer_relog_records() -> Vec<Value> {
    let mux = |seq: u64, kind: &str, msg: Value| json!({"seq": seq, "at": 1_000 + seq, "dir": "mux", "kind": kind, "msg": msg});
    let chunk = |seq: u64, text: &str| {
        json!({"seq": seq, "at": 1_000 + seq, "dir": "in", "kind": "session/update", "msg": {
            "method": "session/update",
            "params": {"sessionId": SID, "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text},
            }},
        }})
    };
    vec![
        mux(
            10,
            "user_message",
            json!({"text": "go", "client": "tui", "promptId": "p1", "turnId": "t1"}),
        ),
        mux(11, "turn_started", json!({"prompt": "go", "promptId": "p1", "turnId": "t1"})),
        chunk(12, "working on it"),
        mux(
            13,
            "user_message",
            json!({"text": "also this", "steer": true, "client": "tui", "promptId": "p2", "turnId": "t1"}),
        ),
        mux(14, "turn_end", json!({"stopReason": "end_turn", "turnId": "t1", "promptId": "p1"})),
        mux(
            15,
            "user_message",
            json!({"text": "also this", "client": "tui", "promptId": "p2", "turnId": "t2"}),
        ),
        mux(16, "turn_started", json!({"prompt": "also this", "promptId": "p2", "turnId": "t2"})),
        chunk(17, "done"),
    ]
}

/// (text, steer, queued) of every user row, in order.
fn user_rows(t: &Transcript) -> Vec<(String, bool, bool)> {
    t.items
        .iter()
        .filter_map(|i| match i {
            Item::User { text, steer, queued } => Some((text.clone(), *steer, *queued)),
            _ => None,
        })
        .collect()
}

fn index_of_user(t: &Transcript, text: &str) -> usize {
    t.items
        .iter()
        .position(|i| matches!(i, Item::User { text: x, .. } if x == text))
        .unwrap_or_else(|| panic!("no user row {text:?}: {:?}", t.items))
}

/// The prompt shows once, as a prompt, where it was sent (inside the turn it missed: RFD 0215
/// rule 1, as `rows/fold.rs` keeps it); the turn it started belongs to its one row.
fn assert_one_relogged_prompt(t: &Transcript) {
    assert_eq!(
        user_rows(t),
        vec![("go".into(), false, false), ("also this".into(), false, false)],
        "items: {:?}",
        t.items
    );
    let turn_end = t.items.iter().position(|i| matches!(i, Item::TurnEnd { .. })).unwrap();
    let relogged = index_of_user(t, "also this");
    assert!(relogged < turn_end, "the re-run prompt stays where it was sent: {:?}", t.items);
    assert_eq!(t.turn_span(relogged), Some((1_016, None)), "t2 belongs to its row");
    assert_eq!(t.user_at.get(&relogged), Some(&1_015));
    assert_eq!(t.turn_span(index_of_user(t, "go")), Some((1_011, Some(1_014))));
}

#[test]
fn steer_relog_live_shows_the_prompt_once() {
    let mut t = Transcript::default();
    let records = steer_relog_records();
    for e in &records[..3] {
        t.apply_event(e);
    }
    // The TUI echoes a steer before the daemon logs it (`tui/mod.rs` send).
    t.items.push(Item::User { text: "also this".into(), steer: true, queued: false });
    t.optimistic.push("also this".into());
    for e in &records[3..] {
        t.apply_event(e);
    }
    assert!(t.optimistic.is_empty());
    assert_one_relogged_prompt(&t);
}

#[test]
fn steer_relog_replayed_from_history_shows_the_prompt_once() {
    let mut t = Transcript::default();
    for e in &steer_relog_records() {
        t.apply_event(e);
    }
    assert_one_relogged_prompt(&t);
}

/// A re-run steer adds no row at the end, so with no turn end logged between them its turn's
/// reply is a reply of its own, not more of the reply before it: as a read of only the newest
/// records draws it (`cli/last_reply.rs`, whose whole-log check found it).
#[test]
fn steer_relog_starts_a_reply_of_its_own() {
    // The first turn's reply goes on after the steer row, and no turn end is logged before the re-run.
    let mut records: Vec<Value> =
        steer_relog_records().into_iter().filter(|r| r["kind"] != "turn_end").collect();
    let more = {
        let mut m = records[2].clone();
        m["msg"]["params"]["update"]["content"]["text"] = json!("and more");
        m["seq"] = json!(14);
        m
    };
    records.insert(4, more);
    let mut t = Transcript::default();
    for e in &records {
        t.apply_event(e);
    }
    let replies: Vec<&str> = t
        .items
        .iter()
        .filter_map(|i| match i {
            Item::Assistant { text } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(replies, vec!["working on it", "and more", "done"], "{:?}", t.items);
}

#[test]
fn steer_relog_split_across_forward_pages_shows_the_prompt_once() {
    // Lag recovery reads forward pages (`afterSeq`); the daemon may repeat the boundary.
    let records = steer_relog_records();
    for split in [4, 5] {
        let mut t = Transcript::default();
        for e in &records[..split] {
            t.apply_event(e);
        }
        assert_eq!(
            user_rows(&t),
            vec![("go".into(), false, false), ("also this".into(), true, false)],
            "before the re-run, the steer shows as a steer"
        );
        for e in &records[split - 1..] {
            t.apply_event(e);
        }
        assert_one_relogged_prompt(&t);
    }
}

#[test]
fn steer_relog_older_page_after_the_later_one_is_dropped() {
    // A transcript only moves forward: records at or below the last applied seq are
    // dropped, so an older page read after a later one adds no second row.
    let records = steer_relog_records();
    let mut t = Transcript::default();
    for e in &records[4..] {
        t.apply_event(e);
    }
    for e in &records[..5] {
        t.apply_event(e);
    }
    assert_eq!(user_rows(&t), vec![("also this".into(), false, false)]);
}

#[test]
fn steer_relog_that_waited_in_the_queue_shows_the_prompt_once() {
    // Another prompt took the turn first: the re-run waits in the queue, then runs.
    let mut records = steer_relog_records();
    records.insert(
        5,
        json!({"seq": 14, "at": 1_014, "dir": "mux", "kind": "queued", "msg": {
            "text": "also this", "client": "tui", "promptId": "p2", "turnId": "t2",
        }}),
    );
    for (i, r) in records.iter_mut().enumerate() {
        r["seq"] = json!(10 + i as u64);
    }
    let mut t = Transcript::default();
    for e in &records {
        t.apply_event(e);
    }
    assert_eq!(
        user_rows(&t),
        vec![("go".into(), false, false), ("also this".into(), false, false)],
        "items: {:?}",
        t.items
    );
}

#[test]
fn steer_then_a_new_prompt_with_the_same_text_keeps_both_rows() {
    // Only the steer's own prompt id replaces it: a later prompt that says the same
    // thing is its own message.
    let mut records = steer_relog_records();
    records[5]["msg"]["promptId"] = json!("p3");
    let mut t = Transcript::default();
    for e in &records {
        t.apply_event(e);
    }
    assert_eq!(
        user_rows(&t),
        vec![
            ("go".into(), false, false),
            ("also this".into(), true, false),
            ("also this".into(), false, false),
        ]
    );
}

/// Numbers `records` (kind, msg) from seq 10, `at` = 1_000 + seq.
fn numbered(records: Vec<(&str, Value)>) -> Vec<Value> {
    records
        .into_iter()
        .enumerate()
        .map(|(i, (kind, msg))| {
            let seq = 10 + i as u64;
            let dir = if kind == "chunk" { "in" } else { "mux" };
            let msg = if kind == "chunk" {
                json!({"method": "session/update", "params": {"sessionId": SID, "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": msg},
                }}})
            } else {
                msg
            };
            let kind = if kind == "chunk" { "session/update" } else { kind };
            json!({"seq": seq, "at": 1_000 + seq, "dir": dir, "kind": kind, "msg": msg})
        })
        .collect()
}

fn prompt(text: &str, id: &str, turn: &str) -> Value {
    json!({"text": text, "client": "tui", "promptId": id, "turnId": turn})
}

fn steer(text: &str, id: &str, turn: &str) -> Value {
    json!({"text": text, "steer": true, "client": "tui", "promptId": id, "turnId": turn})
}

fn turn(kind: &str, id: &str) -> Value {
    json!({"turnId": id, "stopReason": "end_turn", "kind": kind})
}

/// Applies `records`; `echo` names the steers the TUI showed (and queued in `optimistic`)
/// before the daemon logged them, each just before the record at that index.
fn applied(records: &[Value], echo: &[(usize, &str)]) -> Transcript {
    let mut t = Transcript::default();
    for (i, e) in records.iter().enumerate() {
        for (_, text) in echo.iter().filter(|(at, _)| *at == i) {
            t.items.push(Item::User { text: (*text).into(), steer: true, queued: false });
            t.optimistic.push((*text).into());
        }
        t.apply_event(e);
    }
    t
}

#[test]
fn steer_relog_behind_a_queued_prompt_shows_the_prompt_once() {
    // T runs with B queued. Steer S misses T: its re-run queues behind B, and B's own
    // `user_message` comes first (`hub/queue.rs`).
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("queued", prompt("bee", "pb", "tb")),
        ("chunk", json!("working")),
        ("user_message", steer("sea", "ps", "t1")),
        ("turn_end", turn("end", "t1")),
        ("queued", prompt("sea", "ps", "ts")),
        ("user_message", prompt("bee", "pb", "tb")),
        ("turn_started", turn("start", "tb")),
        ("turn_end", turn("end", "tb")),
        ("user_message", prompt("sea", "ps", "ts")),
        ("turn_started", turn("start", "ts")),
    ]);
    for echo in [vec![], vec![(4, "sea")]] {
        let t = applied(&records, &echo);
        assert_eq!(
            user_rows(&t),
            // "sea" stays where it was sent, before "bee" was delivered (RFD 0215 rule 1).
            vec![
                ("go".into(), false, false),
                ("sea".into(), false, false),
                ("bee".into(), false, false),
            ],
            "echo {echo:?}: {:?}",
            t.items
        );
    }
}

#[test]
fn steer_relog_of_two_missed_steers_shows_each_once() {
    // S1 and S2 both get STEER_NO_TURN; S1's re-run takes the turn, S2's waits.
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("user_message", steer("one", "s1", "t1")),
        ("user_message", steer("two", "s2", "t1")),
        ("turn_end", turn("end", "t1")),
        ("user_message", prompt("one", "s1", "t2")),
        ("queued", prompt("two", "s2", "t3")),
        ("turn_started", turn("start", "t2")),
        ("turn_end", turn("end", "t2")),
        ("user_message", prompt("two", "s2", "t3")),
        ("turn_started", turn("start", "t3")),
    ]);
    for echo in [vec![], vec![(2, "one"), (3, "two")], vec![(2, "one"), (2, "two")]] {
        let t = applied(&records, &echo);
        assert_eq!(
            user_rows(&t),
            vec![
                ("go".into(), false, false),
                ("one".into(), false, false),
                ("two".into(), false, false),
            ],
            "echo {echo:?}: {:?}",
            t.items
        );
    }
}

#[test]
fn steer_relog_removes_its_own_row_when_two_steers_were_shown_first() {
    // The TUI showed S1 and S2 before the daemon logged S1: S1's record maps to S1's row.
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("user_message", steer("one", "s1", "t1")),
        ("turn_end", turn("end", "t1")),
        ("user_message", prompt("one", "s1", "t2")),
    ]);
    let t = applied(&records, &[(2, "one"), (2, "two")]);
    // S1 keeps its place, above S2, where it was sent (RFD 0215 rule 4).
    assert_eq!(
        user_rows(&t),
        vec![
            ("go".into(), false, false),
            ("one".into(), false, false),
            ("two".into(), true, false)
        ],
        "{:?}",
        t.items
    );
}

#[test]
fn steer_with_the_text_of_a_queued_prompt_keeps_the_queued_row() {
    // A steer is never a queued prompt starting: the queued row with the same text stays
    // queued, and the steer's re-run (queued behind it) replaces the steer's own row.
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("queued", prompt("same", "pb", "tb")),
        ("user_message", steer("same", "ps", "t1")),
        ("turn_end", turn("end", "t1")),
        ("queued", prompt("same", "ps", "ts")),
        ("user_message", prompt("same", "pb", "tb")),
        ("turn_started", turn("start", "tb")),
        ("turn_end", turn("end", "tb")),
        ("user_message", prompt("same", "ps", "ts")),
    ]);
    let t = applied(&records[..4], &[]);
    assert_eq!(
        user_rows(&t),
        vec![("go".into(), false, false), ("same".into(), true, false)],
        "{:?}",
        t.items
    );
    assert_eq!(docked(&t), [("same", Some("pb"))]);
    let t = applied(&records, &[]);
    assert_eq!(
        user_rows(&t),
        vec![
            ("go".into(), false, false),
            ("same".into(), false, false),
            ("same".into(), false, false),
        ],
        "{:?}",
        t.items
    );
}

/// A subagent's words (its text, now that the Claude bridge sends it to the
/// subagent's view) never join the chat's: `acpmux prompt` and `last` read the
/// newest assistant item, which stays the chat's own answer.
#[test]
fn a_subagents_words_never_join_the_chats_reply() {
    let mut t = Transcript::default();
    let update = |text: &str, subagent: Option<&str>| {
        let mut p = json!({"sessionId": SID, "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}});
        if let Some(s) = subagent {
            p["_meta"] = json!({"acpmux": {"subagent": s}});
        }
        p
    };
    t.apply_update(&update("Checking the merge hook.", Some("s1/toolu_1")));
    t.apply_update(&update("The hook is fixed.", None));
    let said: Vec<&str> = t
        .items
        .iter()
        .filter_map(|i| match i {
            Item::Assistant { text } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(said, ["The hook is fixed."]);
}

/// The same from recorded events (`acpmux last`, a resent prompt's reply, TUI history).
#[test]
fn a_subagents_recorded_words_never_join_the_chats_reply() {
    let mut t = Transcript::default();
    let record = |seq: u64, text: &str, subagent: Option<&str>| {
        let mut params = json!({"sessionId": SID, "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}});
        if let Some(s) = subagent {
            params["_meta"] = json!({"acpmux": {"subagent": s}});
        }
        json!({"seq": seq, "at": 1_000 + seq, "dir": "in", "kind": "agent_message_chunk",
               "msg": {"method": "session/update", "params": params}})
    };
    t.apply_event(&record(1, "Checking the merge hook.", Some("s1/toolu_1")));
    t.apply_event(&record(2, "The hook is fixed.", None));
    let said: Vec<&str> = t
        .items
        .iter()
        .filter_map(|i| match i {
            Item::Assistant { text } => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(said, ["The hook is fixed."]);
}

/// A hibernation's exit and its wake's resume draw no row; an ordinary stop and resume do.
#[test]
fn a_hibernation_and_its_wake_draw_no_row() {
    let mux = |seq: u64, kind: &str, msg: Value| json!({"seq": seq, "at": 1_000 + seq, "dir": "mux", "kind": kind, "msg": msg});
    let mut t = Transcript::default();
    for ev in [
        mux(1, "stopped", json!({"code": 0, "hibernated": true})),
        mux(2, "exited", json!({"code": -15, "hibernated": true})),
        mux(3, "resumed", json!({"level": "exact", "wake": true})),
        mux(4, "config", json!({"replayed": true})),
    ] {
        t.apply_event(&ev);
    }
    assert!(t.items.is_empty(), "{:?}", t.items);
    t.apply_event(&mux(5, "stopped", json!({"code": 0, "hibernated": false})));
    t.apply_event(&mux(6, "resumed", json!({"level": "exact", "wake": false})));
    assert_eq!(t.items.len(), 2, "{:?}", t.items);
}

/// An agent that quit on its own reads as an exit with its reason, never as "agent stopped"; a Stop still reads "agent stopped" (Leo, 2026-11-21: "i dont
/// think 429 should just cause a process to just exit on its own, this is pretty weird").
#[test]
fn an_exit_nobody_asked_for_says_why_and_never_reads_as_a_stop() {
    let mux = |seq: u64, kind: &str, msg: Value| json!({"seq": seq, "at": 1_000 + seq, "dir": "mux", "kind": kind, "msg": msg});
    let mut t = Transcript::default();
    let line =
        "API Error: Request rejected (429) · This request would exceed your account's rate limit";
    t.apply_event(&mux(1, "exited", json!({"code": 0, "reason": "rate_limit", "error": line})));
    t.apply_event(&mux(2, "exited", json!({"code": 0})));
    t.apply_event(&mux(3, "stopped", json!({"code": 0})));
    let texts: Vec<String> = t
        .items
        .iter()
        .filter_map(|i| match i {
            Item::Status { text } => Some(text.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(
        texts,
        [
            format!(
                "agent exited unexpectedly (code 0, rate limited): {line}; the next message resumes it"
            ),
            "agent exited unexpectedly (code 0); the next message resumes it".to_owned(),
            "agent stopped".to_owned(),
        ]
    );
    // The TUI shows every status that starts so with system chatter hidden (`tui/render`).
    assert!(texts[..2].iter().all(|t| t.starts_with("agent exited unexpectedly")));
}

fn user(seq: u64, text: &str) -> Value {
    json!({"seq": seq, "at": 1_000 + seq, "dir": "mux", "kind": "user_message", "msg": {"text": text}})
}

/// The dock: each queued prompt's text and promptId, oldest first.
fn docked(t: &Transcript) -> Vec<(&str, Option<&str>)> {
    t.queue.iter().map(|q| (q.text.as_str(), q.prompt_id.as_deref())).collect()
}

fn user_texts(t: &Transcript) -> Vec<&str> {
    t.items
        .iter()
        .filter_map(|i| match i {
            Item::User { text, .. } => Some(text.as_str()),
            _ => None,
        })
        .collect()
}

/// An older page goes before what is shown, each record once, and keeps the state the TUI
/// set from the session detail after attach.
#[test]
fn prepend_keeps_order_dedupes_and_keeps_session_state() {
    let mut t = Transcript::paging();
    for e in [user(20, "three"), user(21, "four")] {
        t.apply_event(&e);
    }
    // A live update after attach, kept with its place.
    t.apply_update(&json!({"sessionId": SID, "update": {
        "sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": "reply"},
    }, "_meta": {"acpmux": {"seq": 22}}}));
    t.status = "running".into();
    t.mode = Some("plan".into());
    t.model = Some("m1".into());
    t.usage = Some((5, 10));
    t.available_commands = vec!["review".into()];
    t.push_optimistic(
        "sent".into(),
        Item::User { text: "sent".into(), steer: false, queued: false },
    );
    t.layout_dirty_from = usize::MAX;
    let before = t.items.len();

    // The page overlaps the oldest shown record (20) and arrives out of order.
    let added = t.prepend_events(&[user(11, "two"), user(10, "one"), user(20, "three")]);

    assert_eq!(added, 2);
    assert_eq!(t.items.len(), before + 2);
    assert_eq!(user_texts(&t), ["one", "two", "three", "four", "sent"]);
    assert!(
        matches!(t.items.get(4), Some(Item::Assistant { text }) if text == "reply"),
        "{:?}",
        t.items
    );
    assert_eq!(t.oldest_seq(), Some(10));
    assert_eq!(t.last_seq, 22);
    assert_eq!(t.status, "running");
    assert_eq!(t.mode.as_deref(), Some("plan"));
    assert_eq!(t.model.as_deref(), Some("m1"));
    assert_eq!(t.usage, Some((5, 10)));
    assert_eq!(t.available_commands, ["review"]);
    assert_eq!(t.optimistic, ["sent"]);
    assert_eq!(t.layout_dirty_from, 0, "the rebuild lays every row out again");
    assert!(t.removed_items.is_empty());

    // A page of records already shown adds nothing.
    assert_eq!(t.prepend_events(&[user(10, "one"), user(21, "four")]), 0);
    assert_eq!(user_texts(&t), ["one", "two", "three", "four", "sent"]);
    // A live record after the rebuild still lands once, at the end.
    t.apply_event(&user(22, "dup"));
    t.apply_event(&user(23, "five"));
    assert_eq!(user_texts(&t), ["one", "two", "three", "four", "sent", "five"]);
}

/// A message still waiting for its echo keeps the row it was shown as through a rebuild (queued,
/// steer, image names), and its echo after the rebuild consumes that row instead of adding one.
#[test]
fn prepend_keeps_pending_rows_as_shown_and_their_echo_lands_once() {
    let mut t = Transcript::paging();
    t.apply_event(&user(20, "three"));
    t.push_optimistic(
        "next".into(),
        Item::User { text: "next".into(), steer: false, queued: true },
    );
    t.push_optimistic(
        "look".into(),
        Item::User { text: "look\n[image: a.png]".into(), steer: true, queued: false },
    );

    assert_eq!(t.prepend_events(&[user(10, "one")]), 1);
    assert_eq!(docked(&t), [("next", None)]);
    assert!(
        matches!(t.items.get(2), Some(Item::User { text, steer: true, queued: false }) if text == "look\n[image: a.png]")
    );

    // The queued message's turn starts: it leaves the dock for the end, once, and its echo is
    // used up.
    t.apply_event(&user(21, "next"));
    assert_eq!(user_texts(&t), ["one", "three", "look\n[image: a.png]", "next"]);
    assert_eq!(t.optimistic, ["look"]);
    // A second rebuild does not bring the consumed row back.
    assert_eq!(t.prepend_events(&[user(5, "zero")]), 1);
    assert_eq!(user_texts(&t), ["zero", "one", "three", "next", "look\n[image: a.png]"]);
}

/// Only a transcript that pages keeps its records: a CLI stream's grows by its items alone.
#[test]
fn a_plain_transcript_keeps_no_records() {
    let mut t = Transcript::default();
    for seq in 1..=50 {
        t.apply_event(&user(seq, "x"));
    }
    t.apply_update(&json!({"sessionId": SID, "update": {
        "sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": "reply"},
    }, "_meta": {"acpmux": {"seq": 51}}}));
    assert!(t.raw_events.is_empty());
    assert_eq!(t.prepend_events(&[user(0, "older")]), 0, "nothing to rebuild from");
    let mut paged = Transcript::paging();
    paged.apply_event(&user(1, "x"));
    assert_eq!(paged.raw_events.len(), 1);
}

#[test]
fn available_commands_keep_what_each_does() {
    // The terminal's / rows say what a command does, as the GUI's do (cmux#50541).
    let mut t = Transcript::default();
    t.apply_session_update(
        &json!({"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "compact", "description": " Summarize the chat "},
            {"name": "review", "description": ""},
            {"name": "init"},
        ]}),
    );
    assert_eq!(t.available_commands, ["compact", "review", "init"]);
    assert_eq!(t.command_descriptions.len(), 1);
    assert_eq!(t.command_descriptions["compact"], "Summarize the chat");
}

/// Two queued prompts with the same text are told apart by promptId: the daemon may deliver the
/// second first (`hub/queue.rs` reorders by priority), and each delivery takes its own entry.
#[test]
fn two_same_text_queued_prompts_deliver_by_prompt_id_in_order() {
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("queued", prompt("same", "pa", "ta")),
        ("queued", prompt("same", "pb", "tb")),
        ("turn_end", turn("end", "t1")),
        ("user_message", prompt("same", "pb", "tb")),
        ("turn_started", turn("start", "tb")),
        ("chunk", json!("b's reply")),
        ("turn_end", turn("end", "tb")),
        ("user_message", prompt("same", "pa", "ta")),
    ]);
    let t = applied(&records[..4], &[]);
    assert_eq!(user_rows(&t), vec![("go".into(), false, false)], "{:?}", t.items);
    assert_eq!(docked(&t), [("same", Some("pa")), ("same", Some("pb"))]);
    let t = applied(&records[..9], &[]);
    assert_eq!(docked(&t), [("same", Some("pa"))], "pb's delivery took pb's entry");
    let t = applied(&records, &[]);
    assert!(t.queue.is_empty());
    let shown: Vec<String> =
        t.items.iter().filter(|i| !matches!(i, Item::TurnEnd { .. })).map(item_text).collect();
    assert_eq!(shown, ["go", "same", "b's reply", "same"], "{:?}", t.items);

    // Delivered in queue order, each takes the oldest entry with its id.
    let mut in_order = records.clone();
    in_order[5]["msg"] = prompt("same", "pa", "ta");
    in_order[9]["msg"] = prompt("same", "pb", "tb");
    let t = applied(&in_order[..9], &[]);
    assert_eq!(docked(&t), [("same", Some("pb"))]);
}

/// Agent rows that arrive after a prompt was queued draw above the dock: the queued prompt is
/// no row in `items` until it is delivered, and then it lands after them, where it arrived.
#[test]
fn agent_rows_after_a_queued_prompt_stay_above_the_dock() {
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("chunk", json!("first")),
        ("queued", prompt("next", "pn", "tn")),
        ("chunk", json!(" and more")),
        ("turn_end", turn("end", "t1")),
        ("user_message", prompt("next", "pn", "tn")),
    ]);
    let t = applied(&records[..5], &[]);
    assert_eq!(user_rows(&t), vec![("go".into(), false, false)], "no inline queued row");
    assert!(matches!(t.items.last(), Some(Item::Assistant { text }) if text == "first and more"));
    assert_eq!(docked(&t), [("next", Some("pn"))]);
    let t = applied(&records, &[]);
    assert!(t.queue.is_empty());
    assert_eq!(
        user_rows(&t),
        vec![("go".into(), false, false), ("next".into(), false, false)],
        "{:?}",
        t.items
    );
    assert!(matches!(t.items.last(), Some(Item::User { text, .. }) if text == "next"));
}

/// The TUI's own queued send docks as its local echo; the daemon's `queued` record adopts that
/// entry (one row, not two), and a withdrawal (`queue_removed`) takes it and its echo away.
#[test]
fn a_local_queued_echo_is_adopted_once_and_withdrawn_by_prompt_id() {
    let records = numbered(vec![
        ("user_message", prompt("go", "p1", "t1")),
        ("turn_started", turn("start", "t1")),
        ("queued", prompt("later", "pl", "tl")),
        ("queue_removed", json!({"promptId": "pl", "turnId": "tl", "queued": 0})),
    ]);
    let mut t = Transcript::default();
    t.apply_event(&records[0]);
    t.apply_event(&records[1]);
    t.push_optimistic(
        "later".into(),
        Item::User { text: "later".into(), steer: false, queued: true },
    );
    assert_eq!(docked(&t), [("later", None)]);
    assert_eq!(user_rows(&t), vec![("go".into(), false, false)]);
    t.apply_event(&records[2]);
    assert_eq!(docked(&t), [("later", Some("pl"))]);
    t.apply_event(&records[3]);
    assert!(t.queue.is_empty());
    assert!(t.optimistic.is_empty());
}
