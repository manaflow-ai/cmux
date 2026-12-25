#![cfg(acpmux_tests_hub)]
//! `HubEvent::row`, `update_line` and `event_params` ([`Shared`]): connections sending one record
//! share them, and the event ring keeps none once they sent them (cmuxterm-hq#14649).

use super::*;

#[test]
fn watchers_share_a_row_while_one_sends_it() {
    let row = SharedRow::default();
    let mut builds = 0;
    let first = row.get_or_build(|| {
        builds += 1;
        Some(serde_json::json!({"sessionId": "a"}))
    });
    let second = row.get_or_build(|| {
        builds += 1;
        Some(serde_json::json!({"sessionId": "b"}))
    });
    assert_eq!(builds, 1);
    assert!(Arc::ptr_eq(first.as_ref().unwrap(), second.as_ref().unwrap()));
}

#[test]
fn the_ring_keeps_no_row_after_its_watchers_sent_it() {
    let event = row_log::row_event("a");
    let [_, full, _] = &event.row.cells;
    let sent = full.get_or_build(|| Some(serde_json::json!({"spans": vec![0u64; 512]}))).unwrap();
    let held = Arc::downgrade(&sent);
    drop(sent);
    // The ring's copy of the event (`event`) still lives; the row it was sent with does not.
    assert!(held.upgrade().is_none());
    let again = full.get_or_build(|| Some(serde_json::json!({"sessionId": "a"}))).unwrap();
    assert_eq!(*again, serde_json::json!({"sessionId": "a"}));
}

#[test]
fn a_gone_session_builds_no_row() {
    let row = SharedRow::default();
    assert!(row.get_or_build(|| None).is_none());
    assert!(row.get_or_build(|| Some(Value::Null)).is_some());
}

/// The fleet's daemons grew 520 to 900 MB an hour: every event the ring and a connection's queue
/// kept held its record's `session/update` line and `_acpmux/event` params, each a copy of the
/// whole message (a big tool output three times over), until 8,192 later records pushed it out.
#[test]
fn the_ring_keeps_no_line_or_params_after_a_connection_sent_them() {
    let event = row_log::row_event("a");
    // A connection's queue holds its own clone of the event (`server/interest.rs` `Inbox`).
    let queued = event.clone();
    let output = "x".repeat(1 << 20);
    let line = queued.update_line.get_or_build(|| Some(output.clone())).unwrap();
    let params = queued
        .event_params
        .get_or_build(|| Some(serde_json::json!({"output": output.clone()})))
        .unwrap();
    // A second connection sending it meanwhile shares the one copy.
    let shared = event.update_line.get_or_build(|| Some(String::new())).unwrap();
    assert!(Arc::ptr_eq(&line, &shared));
    assert!(event.event_params.held());
    let (sent_line, sent_params) = (Arc::downgrade(&line), Arc::downgrade(&params));
    drop((line, params, shared));
    drop(queued);
    // Sent: the ring's copy of the event still lives, the line and params it was sent with do not.
    assert!(sent_line.upgrade().is_none());
    assert!(sent_params.upgrade().is_none());
    assert!(!event.update_line.held());
    assert!(!event.event_params.held());
}

#[test]
fn a_line_too_large_for_one_frame_is_not_kept() {
    let line: Shared<String> = Shared::default();
    assert!(line.get_or_build(|| None).is_none());
    assert!(!line.held());
    assert_eq!(line.get_or_build(|| Some("l".into())).as_deref().map(String::as_str), Some("l"));
}

/// N connections sending one event build its row once, though each lets go of it before the next
/// takes it (the fan-out tasks run one after another): the build the sample showed N times.
#[test]
fn n_receivers_trigger_one_build_and_the_last_to_take_it_frees_it() {
    const N: usize = 45;
    let event = row_log::row_event("a");
    event.row.fanout.arm(N);
    let builds = std::cell::Cell::new(0);
    let peer_builds = std::cell::Cell::new(0);
    let mut seen = None;
    let mut seen_peer = None;
    for taker in 0..N {
        let owed = event.row.fanout.owed();
        let row = event.row.cells[1]
            .get_or_build_for(owed, || {
                builds.set(builds.get() + 1);
                Some(serde_json::json!({"spans": vec![0u64; 512]}))
            })
            .unwrap();
        let peer = event
            .row
            .peer_cell(true, false)
            .get_or_build_for(owed, || {
                peer_builds.set(peer_builds.get() + 1);
                Some(serde_json::json!({"sessionId": "p"}))
            })
            .unwrap();
        seen.get_or_insert_with(|| Arc::downgrade(&row));
        seen_peer.get_or_insert_with(|| Arc::downgrade(&peer));
        drop((row, peer));
        let last = event.row.fanout.taken();
        assert_eq!(last, taker == N - 1);
        if last {
            assert!(seen.as_ref().unwrap().upgrade().is_some(), "held up to the last take");
            event.row.release();
        }
    }
    assert_eq!((builds.get(), peer_builds.get()), (1, 1), "one build for {N} receivers");
    assert!(seen.unwrap().upgrade().is_none(), "the last receiver's take freed the row");
    assert!(seen_peer.unwrap().upgrade().is_none());
}

/// The hold is bounded: an event owed to one connection holds nothing, and however many events
/// are owed to two, no more than `MAX_HELD_ROWS` rows are held (cmuxterm-hq#14649). Counted by
/// the rows still alive, the counter being shared with the tests running beside this one.
#[test]
fn held_rows_are_bounded_and_dropped_with_their_event() {
    let single = row_log::row_event("one");
    single.row.fanout.arm(1);
    let row =
        single.row.cells[1].get_or_build_for(1, || Some(serde_json::json!({"a": 1}))).unwrap();
    let weak = Arc::downgrade(&row);
    drop(row);
    assert!(weak.upgrade().is_none(), "a row owed to one connection is not held");

    let events: Vec<_> = (0..MAX_HELD_ROWS + 50)
        .map(|n| {
            let event = row_log::row_event(&format!("s{n}"));
            event.row.fanout.arm(2);
            event
        })
        .collect();
    let weaks: Vec<_> = events
        .iter()
        .map(|event| {
            let row = event.row.cells[1]
                .get_or_build_for(2, || Some(serde_json::json!({"spans": vec![0u64; 512]})))
                .unwrap();
            Arc::downgrade(&row)
        })
        .collect();
    let alive = weaks.iter().filter(|w| w.upgrade().is_some()).count();
    assert!(alive <= MAX_HELD_ROWS, "{alive} rows held, bound {MAX_HELD_ROWS}");
    assert!(held_rows() <= MAX_HELD_ROWS);
    // Each event, dropped from the ring with receivers still owing, lets its row go.
    drop(events);
    assert!(weaks.iter().all(|w| w.upgrade().is_none()), "a dropped event kept a row");
}

/// Review of the hold for connections still owed a record: a connection that lags past the
/// record or closes before it takes it never calls `taken`, so a held value stays until the
/// event leaves the ring and every queue. A large one (a tool output, up to a 31 MiB frame) is
/// not held: each connection builds it again, and a small one is still built once.
#[test]
fn a_large_value_is_not_held_for_connections_still_owed_it() {
    let small: Shared<String> = Shared::default();
    drop(small.get_or_build_for(3, || Some("x".repeat(100))));
    assert!(small.held(), "a small line is kept for the two connections still owed it");
    small.release();
    assert!(!small.held());

    let large: Shared<String> = Shared::default();
    drop(large.get_or_build_for(3, || Some("x".repeat(super::shared::HOLD_MAX_BYTES + 1))));
    assert!(!large.held(), "a line past HOLD_MAX_BYTES is kept for no one");

    let params: Shared<serde_json::Value> = Shared::default();
    let big = serde_json::json!({"update": {"content": [{"text": "y".repeat(200 * 1024)}]}});
    drop(params.get_or_build_for(3, || Some(big)));
    assert!(!params.held(), "params past HOLD_MAX_BYTES are kept for no one");
}

#[test]
fn a_value_weight_stops_counting_past_its_cap() {
    use super::shared::Weigh;
    let rows: Vec<_> = (0..100_000).map(|n| serde_json::json!({"n": n, "t": "abc"})).collect();
    let value = serde_json::Value::Array(rows);
    let weight = value.weight(1024);
    assert!(weight > 1024 && weight < 1024 + 64, "{weight}");
    assert_eq!(serde_json::json!("abcd").weight(usize::MAX), 6);
}


#[test]
fn shared_row_shape_and_event_line_release_with_event_row() {
    let event_row = EventRow::default();
    let row = event_row.cells[1]
        .get_or_build_for(2, || Some(serde_json::json!({"a": 1, "b": [1, 2, 3]})))
        .unwrap();
    let s1 = event_row.cells[1].shape_for(&row);
    let s2 = event_row.cells[1].shape_for(&row);
    assert!(Arc::ptr_eq(&s1, &s2));
    let line = event_row.event_line.get_or_build_for(2, || Some("{\"ok\":true}\n".into())).unwrap();
    drop(row);
    drop(s1);
    drop(s2);
    drop(line);
    assert!(event_row.event_line.held(), "event_line held for remaining receiver");
    event_row.release();
    assert!(!event_row.event_line.held(), "event_line released on EventRow::release");
}
