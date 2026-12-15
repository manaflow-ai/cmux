use std::sync::{Arc, Mutex};

use serde_json::Value;

use super::*;

#[derive(Default)]
struct Streams(Mutex<Vec<(Vec<String>, u64)>>);

impl PreviewSource for Streams {
    fn stream(&self, windows: &[String], _long_side: u32, _fps: u32, generation: u64) {
        self.0.lock().unwrap().push((windows.to_vec(), generation));
    }
}

fn hub() -> (PreviewHub, Arc<Streams>, Arc<Mutex<Vec<Value>>>) {
    let streams = Arc::new(Streams::default());
    let hub = PreviewHub::new(streams.clone(), true);
    let lines = Arc::new(Mutex::new(Vec::new()));
    let sink = lines.clone();
    hub.watch(Arc::new(move |line: &Value| {
        sink.lock().unwrap().push(line.clone());
        true
    }));
    (hub, streams, lines)
}

const RECT: Rect = Rect { x: 100.0, y: 100.0, width: 400.0, height: 200.0 };

fn last(lines: &Mutex<Vec<Value>>) -> Value {
    lines.lock().unwrap().last().cloned().unwrap_or(Value::Null)
}

#[test]
fn an_active_session_streams_its_window_and_sends_its_frames() {
    let (hub, streams, lines) = hub();
    hub.activate("s1", "Claude Code");
    hub.note_window("s1", "Claude Code", "42", RECT, "Calculator");
    assert_eq!(streams.0.lock().unwrap().last().unwrap().0, vec!["42".to_string()]);
    hub.frame("42", &[0xff, 0xd8, 0xff]);
    let line = last(&lines);
    assert_eq!(line["session"], "s1");
    assert_eq!(line["card"]["done"], false);
    assert_eq!(line["card"]["app"], "Calculator");
    assert!(line["card"]["frame"].as_str().unwrap().starts_with("data:image/jpeg;base64,"));
}

#[test]
fn the_card_turns_done_when_the_session_is_no_longer_active_and_ignores_later_frames() {
    let (hub, _, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    hub.frame("42", b"one");
    hub.deactivate("s1");
    let done = last(&lines);
    assert_eq!(done["card"]["done"], true);
    let count = lines.lock().unwrap().len();
    // The person's own changes after the turn are never shown.
    hub.frame("42", b"two");
    assert_eq!(lines.lock().unwrap().len(), count);
    assert_eq!(hub.card("s1").unwrap()["frame"], done["card"]["frame"]);
}

#[test]
fn a_closed_window_clears_its_card() {
    let (hub, streams, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    hub.frame("42", b"one");
    hub.window_closed("42");
    assert_eq!(last(&lines)["card"], Value::Null);
    assert!(hub.card("s1").is_none());
    assert_eq!(streams.0.lock().unwrap().last().unwrap().0, Vec::<String>::new());
}

#[test]
fn turning_the_preview_off_removes_every_card_and_stream() {
    let (hub, streams, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    hub.frame("42", b"one");
    hub.set_enabled(false);
    assert_eq!(last(&lines)["card"], Value::Null);
    assert_eq!(streams.0.lock().unwrap().last().unwrap().0, Vec::<String>::new());
    // Off: nothing is noted or streamed.
    hub.note_window("s1", "Codex", "43", RECT, "Notes");
    assert!(hub.streaming().is_empty());
}

#[test]
fn nothing_streams_without_a_watcher() {
    let hub = PreviewHub::new(Arc::new(Streams::default()), true);
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    assert!(hub.streaming().is_empty());
    let id = hub.watch(Arc::new(|_: &Value| true));
    assert_eq!(hub.streaming(), vec!["42".to_string()]);
    hub.unwatch(id);
    assert!(hub.streaming().is_empty());
}

#[test]
fn the_pointer_is_a_fraction_of_the_window_and_counts_clicks() {
    let (hub, _, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    hub.frame("42", b"one");
    hub.cursor(&CursorEvent::Click {
        session: "s1".into(),
        label: "Codex".into(),
        at: Point { x: 300.0, y: 150.0 },
        button: "left".into(),
        count: 1,
    });
    let pointer = last(&lines)["card"]["pointer"].clone();
    assert_eq!(pointer["x"], 0.5);
    assert_eq!(pointer["y"], 0.25);
    assert_eq!(pointer["click"], 1);
    assert_eq!(pointer["windowWidth"], 400.0);
}

#[test]
fn a_late_watcher_gets_the_cards_shown_now() {
    let (hub, _, _) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    hub.frame("42", b"one");
    let got = Arc::new(Mutex::new(Vec::new()));
    let sink = got.clone();
    hub.watch(Arc::new(move |line: &Value| {
        sink.lock().unwrap().push(line.clone());
        true
    }));
    assert_eq!(got.lock().unwrap().len(), 1);
    assert_eq!(got.lock().unwrap()[0]["session"], "s1");
}

#[test]
fn old_done_cards_go_first_beyond_the_limit() {
    let (hub, _, lines) = hub();
    for i in 0..=MAX_CARDS {
        let session = format!("s{i}");
        let window = format!("{}", 100 + i);
        hub.activate(&session, "Codex");
        hub.note_window(&session, "Codex", &window, RECT, "Notes");
        hub.frame(&window, b"x");
        hub.deactivate(&session);
    }
    assert!(hub.card("s0").is_none());
    assert!(hub.card(&format!("s{MAX_CARDS}")).is_some());
    assert!(lines.lock().unwrap().iter().any(|l| l["session"] == "s0" && l["card"].is_null()));
}

#[test]
fn the_same_frame_again_sends_nothing() {
    let (hub, _, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    hub.frame("42", b"one");
    let count = lines.lock().unwrap().len();
    hub.frame("42", b"one");
    hub.frame("42", b"one");
    assert_eq!(lines.lock().unwrap().len(), count);
    hub.frame("42", b"two");
    assert_eq!(lines.lock().unwrap().len(), count + 1);
}

#[test]
fn a_same_window_handoff_rejects_frames_from_the_previous_stream() {
    let (hub, streams, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Notes");
    let first_generation = streams.0.lock().unwrap().last().unwrap().1;
    hub.frame_for_generation("42", first_generation, b"session one");

    hub.activate("s2", "Codex");
    hub.note_window("s2", "Codex", "42", RECT, "Notes");
    let second_generation = streams.0.lock().unwrap().last().unwrap().1;
    assert_ne!(first_generation, second_generation);
    let count = lines.lock().unwrap().len();

    // The old ScreenCaptureKit callback can arrive after the new session has
    // claimed the same window. It must not paint either card.
    hub.frame_for_generation("42", first_generation, b"stale session one");
    assert_eq!(lines.lock().unwrap().len(), count);
    assert_eq!(hub.card("s2"), None);
    hub.window_closed_for_generation("42", first_generation);
    assert!(hub.card("s1").is_some(), "a stale close must not clear the new stream");

    hub.frame_for_generation("42", second_generation, b"session two");
    assert_eq!(hub.card("s2").unwrap()["frame"], hub.card("s1").unwrap()["frame"]);
}

#[test]
fn sync_window_updates_moved_window_rect_without_restarting_stream() {
    let (hub, streams, lines) = hub();
    hub.activate("s1", "Codex");
    hub.note_window("s1", "Codex", "42", RECT, "Chrome");
    let gen_before = streams.0.lock().unwrap().last().unwrap().1;
    hub.frame("42", b"one");

    let moved = Rect { x: 200.0, y: 300.0, width: 400.0, height: 200.0 };
    hub.sync_window("s1", "Codex", "42", moved, "Chrome");
    assert_eq!(streams.0.lock().unwrap().last().unwrap().1, gen_before);

    hub.cursor(&CursorEvent::Click {
        session: "s1".into(),
        label: "Codex".into(),
        at: Point { x: 300.0, y: 400.0 },
        button: "left".into(),
        count: 1,
    });
    let pointer = last(&lines)["card"]["pointer"].clone();
    assert_eq!(pointer["x"], 0.25);
    assert_eq!(pointer["y"], 0.5);
}

#[test]
fn disabling_capture_clears_preview_history_for_current_and_new_watchers() {
    let (hub, streams, lines) = hub();
    hub.activate("s1", "Fixture");
    hub.note_window("s1", "Fixture", "42", RECT, "Fixture");
    let before = streams.0.lock().unwrap().last().unwrap().1;
    hub.frame_for_generation("42", before, b"synthetic-old");
    assert!(hub.card("s1").is_some());

    hub.set_enabled(false);
    assert!(hub.card("s1").is_none());
    assert!(last(&lines)["card"].is_null());
    assert!(hub.streaming().is_empty());

    let got = Arc::new(Mutex::new(Vec::new()));
    let sink = got.clone();
    let watcher = hub.watch(Arc::new(move |line: &Value| {
        sink.lock().unwrap().push(line.clone());
        true
    }));
    assert!(got.lock().unwrap().is_empty());

    hub.set_enabled(true);
    hub.note_window("s1", "Fixture", "42", RECT, "Fixture");
    let after = streams.0.lock().unwrap().last().unwrap().1;
    assert_ne!(before, after);
    assert!(hub.card("s1").is_none());
    assert!(got.lock().unwrap().is_empty());

    hub.frame_for_generation("42", after, b"synthetic-current");
    assert!(hub.card("s1").is_some());
    assert_eq!(got.lock().unwrap().len(), 1);
    hub.unwatch(watcher);
}

#[test]
fn simultaneous_preview_sessions_keep_distinct_window_frames() {
    let (hub, _, _) = hub();
    hub.activate("s1", "Fixture");
    hub.note_window("s1", "Fixture", "42", RECT, "Fixture");
    hub.activate("s2", "Fixture");
    hub.note_window("s2", "Fixture", "43", RECT, "Fixture");

    hub.frame("42", b"synthetic-first");
    let first = hub.card("s1").unwrap()["frame"].clone();
    assert!(hub.card("s2").is_none());

    hub.frame("43", b"synthetic-second");
    let second = hub.card("s2").unwrap()["frame"].clone();
    assert_ne!(first, second);
    assert_eq!(hub.card("s1").unwrap()["frame"], first);

    hub.deactivate("s1");
    hub.frame("43", b"synthetic-next");
    assert_eq!(hub.card("s1").unwrap()["frame"], first);
    assert_ne!(hub.card("s2").unwrap()["frame"], second);
}

#[test]
fn frame_and_cursor_events_do_not_rebuild_the_stream_set() {
    for count in [1usize, 2, 4, 8, 16, 32] {
        let (hub, streams, lines) = hub();
        for index in 0..count {
            let session = format!("s{index}");
            let window = format!("w{index}");
            hub.activate(&session, "Codex");
            hub.note_window(&session, "Codex", &window, RECT, "Fixture");
        }
        let before = hub.state.lock().unwrap().stream_reconciliations;
        let stream_calls = streams.0.lock().unwrap().len();
        let generation = hub.state.lock().unwrap().streaming_generation;
        for index in 0..count {
            let session = format!("s{index}");
            let window = format!("w{index}");
            hub.frame_for_generation(&window, generation, b"first");
            hub.cursor(&CursorEvent::Click {
                session: session.clone(),
                label: "Codex".into(),
                at: Point { x: 200.0, y: 150.0 },
                button: "left".into(),
                count: 1,
            });
            hub.frame_for_generation(&window, generation, b"second");
            let card = hub.card(&session).unwrap();
            assert_eq!(card["pointer"]["x"], 0.25);
            assert_eq!(card["pointer"]["y"], 0.25);
            assert_eq!(card["pointer"]["click"], 1);
            assert_eq!(card["frame"], "data:image/jpeg;base64,c2Vjb25k");
        }
        assert_eq!(lines.lock().unwrap().len(), 3 * count);
        assert_eq!(streams.0.lock().unwrap().len(), stream_calls);
        assert_eq!(hub.state.lock().unwrap().stream_reconciliations, before);

        // Membership and generation changes still go through reconciliation.
        hub.set_enabled(false);
        assert!(hub.streaming().is_empty());
        assert!(hub.state.lock().unwrap().stream_reconciliations > before);
        assert!(hub.card("s0").is_none());
    }
}

#[test]
fn activation_preserves_preview_membership_without_reconciliation() {
    for count in [1usize, 2, 4, 8, 16, 32] {
        let (hub, streams, lines) = hub();
        let before = hub.state.lock().unwrap().stream_reconciliations;
        for i in 0..count {
            hub.activate(&format!("s{i}"), "Fixture");
        }
        assert_eq!(hub.state.lock().unwrap().stream_reconciliations, before);
        assert!(hub.streaming().is_empty());

        for i in 0..count {
            hub.note_window(&format!("s{i}"), "Fixture", &format!("w{i}"), RECT, "Fixture");
        }
        let generation = hub.state.lock().unwrap().streaming_generation;
        for i in 0..count {
            hub.frame_for_generation(&format!("w{i}"), generation, b"synthetic");
        }

        let before = hub.state.lock().unwrap().stream_reconciliations;
        let stream_calls = streams.0.lock().unwrap().len();
        let line_count = lines.lock().unwrap().len();
        for _ in 0..4 {
            for i in 0..count {
                hub.activate(&format!("s{i}"), "Fixture");
            }
        }
        assert_eq!(hub.state.lock().unwrap().stream_reconciliations, before);
        assert_eq!(streams.0.lock().unwrap().len(), stream_calls);
        assert_eq!(lines.lock().unwrap().len(), line_count);
        assert_eq!(hub.streaming().len(), count);
        assert_eq!(hub.state.lock().unwrap().streaming_generation, generation);

        // Reactivating a done card still publishes its current state.
        hub.deactivate("s0");
        let before = hub.state.lock().unwrap().stream_reconciliations;
        if hub.card("s0").is_some() {
            hub.activate("s0", "Renamed fixture");
            let card = hub.card("s0").unwrap();
            assert_eq!(card["done"], false);
            assert_eq!(card["label"], "Renamed fixture");
            assert_eq!(last(&lines)["card"], card);
            assert_eq!(hub.state.lock().unwrap().stream_reconciliations, before);
        }

        hub.set_enabled(false);
        assert!(hub.streaming().is_empty());
        assert!(hub.card("s0").is_none());
    }
}

#[test]
fn obsolete_preview_frames_skip_base64_encoding() {
    for count in [1usize, 2, 4, 8, 16, 32] {
        let (hub, streams, lines) = hub();
        for i in 0..count {
            let session = format!("s{i}");
            hub.activate(&session, "Fixture");
            hub.note_window(&session, "Fixture", &format!("w{i}"), RECT, "Fixture");
        }
        let old = streams.0.lock().unwrap().last().unwrap().1;
        // Restart the stream even though the requested window set is unchanged.
        hub.note_window("s0", "Fixture", "w0", RECT, "Fixture");
        let current = streams.0.lock().unwrap().last().unwrap().1;
        assert_ne!(old, current);
        for i in 0..count {
            hub.frame_with_encoder(&format!("w{i}"), old, b"stale", |_| {
                panic!("obsolete generation must not invoke the encoder")
            });
        }
        assert!(lines.lock().unwrap().is_empty());

        for i in 0..count {
            let session = format!("s{i}");
            hub.frame_for_generation(&format!("w{i}"), current, b"live");
            assert_eq!(
                hub.card(&session).unwrap()["frame"],
                "data:image/jpeg;base64,bGl2ZQ=="
            );
        }
        assert_eq!(lines.lock().unwrap().len(), count);

        hub.set_enabled(false);
        let disabled = hub.state.lock().unwrap().streaming_generation;
        hub.frame_with_encoder("w0", disabled, b"disabled", |_| {
            panic!("disabled preview must not invoke the encoder")
        });
        assert!(hub.card("s0").is_none());
    }
}

#[test]
fn preview_generation_is_rechecked_after_encoding() {
    let (hub, streams, lines) = hub();
    hub.activate("s0", "Fixture");
    hub.note_window("s0", "Fixture", "42", RECT, "Fixture");
    let old = streams.0.lock().unwrap().last().unwrap().1;

    // Model a stream restart occurring while a frame is being encoded. The
    // encoder must run outside the mutex and publication must still be fenced.
    hub.frame_with_encoder("42", old, b"stale", |_| {
        hub.note_window("s0", "Fixture", "42", RECT, "Fixture");
        Arc::from("data:image/jpeg;base64,c3RhbGU=")
    });
    assert!(hub.card("s0").is_none());
    assert!(lines.lock().unwrap().is_empty());

    let current = streams.0.lock().unwrap().last().unwrap().1;
    assert_ne!(old, current);
    hub.frame_for_generation("42", current, b"fresh");
    assert_eq!(hub.card("s0").unwrap()["frame"], "data:image/jpeg;base64,ZnJlc2g=");
    assert_eq!(lines.lock().unwrap().len(), 1);
}

#[test]
fn non_pointer_events_seed_preview_cursor_without_moving_in_bounds_pointer() {
    let (hub, _, lines) = hub();
    hub.activate("s1", "Codex");
    hub.cursor(&CursorEvent::Look {
        session: "s1".into(),
        label: "Codex".into(),
        at: Some(Point { x: 300.0, y: 200.0 }),
        rect: Some(RECT),
    });
    hub.sync_window("s1", "Codex", "42", RECT, "Calculator");
    hub.frame("42", b"one");
    let seeded = last(&lines)["card"]["pointer"].clone();
    assert_eq!(seeded["x"], 0.5);
    assert_eq!(seeded["y"], 0.5);
    assert_eq!(seeded["click"], 0);

    // An explicit click moves the preview cursor to the clicked spot.
    hub.cursor(&CursorEvent::Click {
        session: "s1".into(),
        label: "Codex".into(),
        at: Point { x: 200.0, y: 150.0 },
        button: "left".into(),
        count: 1,
    });
    let clicked = last(&lines)["card"]["pointer"].clone();
    assert_eq!(clicked["x"], 0.25);
    assert_eq!(clicked["y"], 0.25);

    // Typing and looking on the same window keep the cursor where it clicked.
    hub.cursor(&CursorEvent::Typing {
        session: "s1".into(),
        label: "Codex".into(),
        at: Some(Point { x: 300.0, y: 200.0 }),
        text: "42".into(),
    });
    hub.cursor(&CursorEvent::Look {
        session: "s1".into(),
        label: "Codex".into(),
        at: Some(Point { x: 300.0, y: 200.0 }),
        rect: Some(RECT),
    });
    let kept = hub.card("s1").unwrap()["pointer"].clone();
    assert_eq!(kept["x"], 0.25);
    assert_eq!(kept["y"], 0.25);

    // Switching to another window whose rect does not contain the old pointer re-seeds it.
    let other = Rect { x: 900.0, y: 500.0, width: 400.0, height: 200.0 };
    hub.cursor(&CursorEvent::Look {
        session: "s1".into(),
        label: "Codex".into(),
        at: Some(Point { x: 1100.0, y: 600.0 }),
        rect: Some(other),
    });
    hub.sync_window("s1", "Codex", "43", other, "Notes");
    hub.frame("43", b"two");
    let reseeded = last(&lines)["card"]["pointer"].clone();
    assert_eq!(reseeded["x"], 0.5);
    assert_eq!(reseeded["y"], 0.5);
}

#[test]
fn sync_window_fences_returning_session_handoff_on_same_window() {
    let (hub, streams, _) = hub();
    hub.activate("s1", "Codex");
    hub.sync_window("s1", "Codex", "42", RECT, "Notes");
    let gen1 = streams.0.lock().unwrap().last().unwrap().1;

    hub.activate("s2", "Claude");
    hub.sync_window("s2", "Claude", "42", RECT, "Notes");
    let gen2 = streams.0.lock().unwrap().last().unwrap().1;
    assert_ne!(gen1, gen2);

    // s1 still has card.window == Some("42"), but s2 also holds "42", so reclaiming fences.
    hub.sync_window("s1", "Codex", "42", RECT, "Notes");
    let gen3 = streams.0.lock().unwrap().last().unwrap().1;
    assert_ne!(gen2, gen3);
}
