use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::{ActivityReporter, App};
use crate::cursor::CursorEvent;
use crate::desktop::Point;

struct Rig {
    lines: Arc<Mutex<Vec<Value>>>,
    now: Arc<AtomicI64>,
    reporter: ActivityReporter,
}

fn rig() -> Rig {
    let lines = Arc::new(Mutex::new(Vec::new()));
    let now = Arc::new(AtomicI64::new(1_000_000));
    let reporter = {
        let lines = Arc::clone(&lines);
        let now = Arc::clone(&now);
        ActivityReporter::with_clock(
            Arc::new(move |line: &Value| lines.lock().unwrap().push(line.clone())),
            Arc::new(move || now.load(Ordering::SeqCst)),
        )
    };
    Rig { lines, now, reporter }
}

impl Rig {
    fn take(&self) -> Vec<Value> {
        std::mem::take(&mut *self.lines.lock().unwrap())
    }
    fn advance(&self, ms: i64) {
        self.now.fetch_add(ms, Ordering::SeqCst);
    }
}

fn click(session: &str, x: f64) -> CursorEvent {
    CursorEvent::Click {
        session: session.into(),
        label: "Claude Code".into(),
        at: Point { x, y: 20.0 },
        button: "left".into(),
        count: 1,
    }
}

fn safari() -> App {
    App { id: "com.apple.Safari".into(), name: "Safari".into(), pid: Some(4242) }
}

#[test]
fn an_action_reports_the_session_with_its_app_then_throttles() {
    let rig = rig();
    rig.reporter.note_target("s1", "Claude Code", "77", safari());
    let lines = rig.take();
    assert_eq!(lines.len(), 1, "{lines:?}");
    assert_eq!(
        lines[0],
        json!({"type": "activity", "session": "s1", "label": "Claude Code",
               "app": {"id": "com.apple.Safari", "name": "Safari", "pid": 4242}, "at_ms": 1_000_000})
    );
    // Within the interval, an action that changes nothing sends nothing.
    rig.advance(100);
    rig.reporter.note_cursor(&click("s1", 10.0));
    assert!(rig.take().is_empty());
    // After it, the next action says when it acted.
    rig.advance(super::MIN_INTERVAL_MS);
    rig.reporter.note_cursor(&click("s1", 11.0));
    let lines = rig.take();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0]["at_ms"], 1_000_000 + 100 + super::MIN_INTERVAL_MS);
}

#[test]
fn a_hide_ends_the_session_once() {
    let rig = rig();
    rig.reporter.note_cursor(&click("s1", 1.0));
    rig.take();
    rig.reporter.note_cursor(&CursorEvent::Hide { session: "s1".into() });
    rig.reporter.note_cursor(&CursorEvent::Hide { session: "s1".into() });
    assert_eq!(rig.take(), vec![json!({"type": "activity", "session": "s1", "ended": true})]);
    assert!(rig.reporter.window_of("s1").is_none());
}

#[test]
fn a_stopped_session_says_so_and_its_refused_calls_are_no_action() {
    let rig = rig();
    rig.reporter.note_target("s1", "Codex", "77", safari());
    rig.take();
    rig.advance(10);
    rig.reporter.note_stopped("s1", true);
    let lines = rig.take();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0]["stopped"], true);
    assert_eq!(lines[0]["at_ms"], 1_000_000, "the stop is not an action");
    // The engine's red Stopped event, then refused calls: no line, no newer action.
    rig.advance(5_000);
    rig.reporter.note_cursor(&CursorEvent::Refused {
        session: "s1".into(),
        label: "Codex".into(),
        at: None,
        reason: "Stopped".into(),
        ends: true,
    });
    rig.reporter.note_cursor(&click("s1", 3.0));
    assert!(rig.take().is_empty());
    rig.reporter.note_stopped("s1", false);
    let lines = rig.take();
    assert_eq!(lines.len(), 1);
    assert!(lines[0].get("stopped").is_none(), "{lines:?}");
}

#[test]
fn a_stop_outlives_the_sessions_cursor() {
    let rig = rig();
    rig.reporter.note_cursor(&click("s1", 1.0));
    rig.reporter.note_stopped("s1", true);
    rig.reporter.note_cursor(&CursorEvent::Hide { session: "s1".into() });
    rig.take();
    // The same session's question shows it again, still stopped.
    rig.reporter.note_question("s1", "Codex", "com.apple.Notes", "Notes");
    let lines = rig.take();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0]["stopped"], true);
    assert_eq!(lines[0]["app"]["name"], "Notes");
}

#[test]
fn it_keeps_the_window_and_cursor_point_for_show_window_and_show_cursor() {
    let rig = rig();
    assert!(rig.reporter.window_of("s1").is_none());
    rig.reporter.note_target("s1", "Claude Code", "77", safari());
    rig.reporter.note_cursor(&click("s1", 42.0));
    assert_eq!(rig.reporter.window_of("s1"), Some(("77".to_string(), Some(4242))));
    let (at, label) = rig.reporter.point_of("s1").expect("a point");
    assert_eq!((at.x, at.y, label.as_str()), (42.0, 20.0, "Claude Code"));
}

#[test]
fn labels_and_app_names_are_one_bounded_line() {
    let rig = rig();
    let long = format!("a\nb{}", "x".repeat(200));
    rig.reporter.note_target(
        "s1",
        &long,
        "1",
        App { id: "id".into(), name: long.clone(), pid: None },
    );
    let line = rig.take().remove(0);
    let label = line["label"].as_str().unwrap();
    assert_eq!(label.chars().count(), 80);
    assert!(!label.contains('\n'));
    assert_eq!(line["app"]["name"].as_str().unwrap().chars().count(), 80);
    assert!(line["app"].get("pid").is_none());
}

#[test]
fn it_keeps_at_most_max_sessions() {
    let rig = rig();
    for n in 0..(super::MAX_SESSIONS + 5) {
        rig.advance(1);
        rig.reporter.note_cursor(&click(&format!("s{n}"), 1.0));
    }
    assert!(rig.reporter.point_of("s0").is_none(), "the oldest went first");
    assert!(rig.reporter.point_of(&format!("s{}", super::MAX_SESSIONS + 4)).is_some());
}

#[test]
fn clear_ends_every_tracked_session_including_stopped_ones() {
    let rig = rig();
    rig.reporter.note_target("s1", "Claude Code", "77", safari());
    rig.reporter.note_stopped("s1", true);
    rig.take();
    rig.reporter.clear();
    assert_eq!(rig.take(), vec![json!({"type": "activity", "session": "s1", "ended": true})]);
    assert!(rig.reporter.window_of("s1").is_none());
    rig.reporter.clear();
    assert!(rig.take().is_empty(), "a second clear emits nothing");
}

#[test]
fn activity_cursor_forwards_target_window_to_inner_sink() {
    use crate::cursor::CursorSink;

    #[derive(Default)]
    struct TargetRecorder(Mutex<Vec<(String, Option<String>)>>);
    impl CursorSink for TargetRecorder {
        fn show(&self, _event: CursorEvent) {}
        fn set_target_window(&self, session: &str, window_id: Option<&str>) {
            self.0.lock().unwrap().push((session.to_string(), window_id.map(str::to_string)));
        }
    }

    let rig = rig();
    let inner = Arc::new(TargetRecorder::default());
    let sink = super::ActivityCursor { reporter: Arc::new(rig.reporter), inner: inner.clone() };
    sink.set_target_window("s1", Some("42"));
    sink.set_target_window("s1", None);
    assert_eq!(
        *inner.0.lock().unwrap(),
        vec![("s1".to_string(), Some("42".to_string())), ("s1".to_string(), None)]
    );
}

#[test]
fn activity_notifications_contain_only_operational_metadata() {
    let rig = rig();
    rig.reporter.note_target("s1", "Fixture", "window-fixture", safari());
    let initial = rig.take();
    assert_eq!(initial.len(), 1);
    for event in [
        CursorEvent::Typing {
            session: "s1".into(),
            label: "Fixture".into(),
            at: Some(Point { x: 10.0, y: 20.0 }),
            text: "synthetic-private-text".into(),
        },
        CursorEvent::Keys {
            session: "s1".into(),
            label: "Fixture".into(),
            at: None,
            keys: "synthetic-private-key-sequence".into(),
        },
        CursorEvent::Refused {
            session: "s1".into(),
            label: "Fixture".into(),
            at: None,
            reason: "synthetic-private-diagnostic".into(),
            ends: true,
        },
    ] {
        rig.advance(super::MIN_INTERVAL_MS);
        rig.reporter.note_cursor(&event);
        let lines = rig.take();
        assert_eq!(
            lines,
            vec![json!({
                "type": "activity",
                "session": "s1",
                "label": "Fixture",
                "app": {"id": "com.apple.Safari", "name": "Safari", "pid": 4242},
                "at_ms": rig.now.load(Ordering::SeqCst)
            })]
        );
    }
}

#[test]
fn ending_a_session_discards_its_last_target_and_cursor_without_affecting_peers() {
    let rig = rig();
    rig.reporter.note_target("s1", "Fixture one", "77", safari());
    rig.reporter.note_cursor(&click("s1", 1.0));
    rig.reporter.note_target(
        "s2",
        "Fixture two",
        "88",
        App { id: "example.fixture".into(), name: "Fixture".into(), pid: Some(42) },
    );
    rig.reporter.note_cursor(&click("s2", 2.0));
    rig.take();

    rig.reporter.note_cursor(&CursorEvent::Hide { session: "s1".into() });
    assert_eq!(rig.take(), vec![json!({"type": "activity", "session": "s1", "ended": true})]);
    assert!(rig.reporter.window_of("s1").is_none());
    assert!(rig.reporter.point_of("s1").is_none());
    assert_eq!(rig.reporter.window_of("s2"), Some(("88".into(), Some(42))));
    assert_eq!(rig.reporter.point_of("s2").map(|(point, _)| point.x), Some(2.0));

    rig.reporter.note_cursor(&click("s1", 3.0));
    let lines = rig.take();
    assert_eq!(lines.len(), 1);
    assert!(lines.iter().all(|line| line.get("app").is_none()));
    assert!(rig.reporter.window_of("s1").is_none());

    rig.reporter.clear();
    let ended = rig.take();
    assert_eq!(ended.len(), 2);
    assert!(ended.iter().all(|line| line["ended"] == true));
    for session in ["s1", "s2"] {
        assert!(rig.reporter.window_of(session).is_none());
        assert!(rig.reporter.point_of(session).is_none());
    }
}
