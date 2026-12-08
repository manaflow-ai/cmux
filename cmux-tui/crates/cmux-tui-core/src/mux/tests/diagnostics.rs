//! Reconnect checkpoint skips and per-mux diagnostic reporters.

use super::*;

/// A machine resume reconnects every hosted terminal at once. Checkpoint
/// capture can lose its consistency race while those reconnects append to
/// the journal, but the skipped optimization is recovered by replaying
/// from the previous boundary. It must stay out of the user-facing status
/// stream even when it repeats or a later successful checkpoint re-arms
/// diagnostic logging.
#[test]
fn reconnect_checkpoint_skip_does_not_emit_status() {
    let mux = test_mux();
    let diagnostics = Arc::new(Mutex::new(Vec::<String>::new()));
    let diagnostics_for_reporter = Arc::clone(&diagnostics);
    assert!(mux.set_diagnostic_reporter(Arc::new(move |message| {
        diagnostics_for_reporter.lock().unwrap().push(message.to_string());
    })));
    assert!(!mux.set_diagnostic_reporter(Arc::new(|_| {})));
    let events = mux.subscribe();
    let skip_statuses = |events: &MuxEventReceiver| {
        events
            .try_iter()
            .filter(|event| {
                matches!(event, MuxEvent::Status(message)
                        if message.contains("reconnect checkpoint"))
            })
            .count()
    };

    let error = anyhow::anyhow!("session changed during checkpoint capture");
    mux.report_skipped_reconnect_checkpoint("term_one", &error);
    mux.report_skipped_reconnect_checkpoint("term_two", &error);
    mux.report_skipped_reconnect_checkpoint("term_one", &error);
    assert_eq!(
        skip_statuses(&events),
        0,
        "recoverable checkpoint skips must not enter the status stream"
    );

    mux.note_reconnect_checkpoint_captured();
    mux.report_skipped_reconnect_checkpoint("term_three", &error);
    assert_eq!(
        skip_statuses(&events),
        0,
        "re-armed diagnostic logging must remain out of the status stream"
    );
    assert_eq!(
            &*diagnostics.lock().unwrap(),
            &vec![
                "skipped terminal term_one reconnect checkpoint (replay starts from the previous boundary): session changed during checkpoint capture".to_string(),
                "skipped terminal term_three reconnect checkpoint (replay starts from the previous boundary): session changed during checkpoint capture".to_string(),
            ]
        );
}

#[test]
fn diagnostic_reporters_are_scoped_to_each_mux_and_first_writer_wins() {
    let first = test_mux();
    let second = test_mux();
    let first_reports = Arc::new(Mutex::new(Vec::<String>::new()));
    let second_reports = Arc::new(Mutex::new(Vec::<String>::new()));

    let first_reports_sink = Arc::clone(&first_reports);
    assert!(first.set_diagnostic_reporter(Arc::new(move |message| {
        first_reports_sink.lock().unwrap().push(message.to_string());
    })));
    assert!(!first.set_diagnostic_reporter(Arc::new(|_| {})));

    let second_reports_sink = Arc::clone(&second_reports);
    assert!(second.set_diagnostic_reporter(Arc::new(move |message| {
        second_reports_sink.lock().unwrap().push(message.to_string());
    })));

    let error = anyhow::anyhow!("checkpoint race");
    first.report_skipped_reconnect_checkpoint("first", &error);
    second.report_skipped_reconnect_checkpoint("second", &error);

    assert_eq!(
            &*first_reports.lock().unwrap(),
            &["skipped terminal first reconnect checkpoint (replay starts from the previous boundary): checkpoint race".to_string()]
        );
    assert_eq!(
            &*second_reports.lock().unwrap(),
            &["skipped terminal second reconnect checkpoint (replay starts from the previous boundary): checkpoint race".to_string()]
        );
}

#[test]
fn diagnostic_reporter_receives_skip_reported_before_installation() {
    let mux = test_mux();
    let diagnostics = Arc::new(Mutex::new(Vec::<String>::new()));
    let error = anyhow::anyhow!("startup checkpoint race");

    mux.report_skipped_reconnect_checkpoint("startup", &error);
    assert!(diagnostics.lock().unwrap().is_empty());

    let diagnostics_for_reporter = Arc::clone(&diagnostics);
    assert!(mux.set_diagnostic_reporter(Arc::new(move |message| {
        diagnostics_for_reporter.lock().unwrap().push(message.to_string());
    })));
    assert_eq!(
            &*diagnostics.lock().unwrap(),
            &["skipped terminal startup reconnect checkpoint (replay starts from the previous boundary): startup checkpoint race".to_string()]
        );
}

/// One `history.trail.record` step of `tab` in `workspace` at `at_ms`.
fn trail_step(tab: &str, workspace: &str, at_ms: i64) -> Map<String, Value> {
    let mut fields = Map::new();
    fields.insert("window".into(), serde_json::json!("window-1"));
    fields.insert("at_ms".into(), serde_json::json!(at_ms.to_string()));
    fields.insert(
        "location".into(),
        serde_json::json!({"machine": "local", "tab": tab, "title": tab, "workspace": workspace}),
    );
    fields
}

/// Records `steps` location steps, each in its own workspace a second apart
/// (each is appended), then one step the trail refuses (no location).
fn record_trail_steps(mux: &Arc<Mux>, steps: usize) {
    let mut at_ms = 1_000_000_i64;
    for step in 0..steps {
        at_ms += 1_000;
        let fields = trail_step(&format!("tab_{step}"), &format!("ws_{step}"), at_ms);
        let answer = crate::history_ops::mutate_for_test(
            mux,
            &format!("trail-step-{step}"),
            "history.trail.record",
            &fields,
        )
        .expect("the step is recorded");
        assert_eq!(answer["recorded"], true, "step {step} did not change the trail");
    }
    let mut refused = Map::new();
    refused.insert("window".into(), serde_json::json!("window-1"));
    crate::history_ops::mutate_for_test(mux, "trail-refused", "history.trail.record", &refused)
        .expect_err("a step with no location is refused");
}

fn trail_lines(sink: &Arc<Mutex<Vec<String>>>, word: &str) -> usize {
    sink.lock()
        .unwrap()
        .iter()
        .filter(|line| line.starts_with("history.trail.record: ") && line.contains(word))
        .count()
}

/// Every settled focus of the app is one `history.trail.record`, and the
/// daemon logged each accepted one through its diagnostic sink, which the
/// client log writes at WARN: 8,857 of the 9,526 lines of a 17-day log were
/// "accepted location" warnings. An accepted step is a routine record: it
/// goes to the note sink (INFO in the client log), and the diagnostic sink
/// gets only the refusal. Counted at two trail lengths: none of the accepted
/// steps reaches the diagnostic sink, however many there are.
#[test]
fn accepted_location_steps_are_notes_and_only_a_refusal_is_a_diagnostic() {
    for steps in [200usize, 2_000] {
        let root = std::env::temp_dir()
            .join(format!("cmux-trail-notes-{steps}-{}", crate::workspace_registry::new_uuid_v4()));
        let mux = open_persistent_test_mux(&format!("trail-notes-{steps}"), &root);
        let notes = Arc::new(Mutex::new(Vec::<String>::new()));
        let diagnostics = Arc::new(Mutex::new(Vec::<String>::new()));
        let (note_sink, diagnostic_sink) = (Arc::clone(&notes), Arc::clone(&diagnostics));
        assert!(mux.set_note_reporter(Arc::new(move |message| {
            note_sink.lock().unwrap().push(message.to_string());
        })));
        assert!(!mux.set_note_reporter(Arc::new(|_| {})), "the first note sink stays");
        assert!(mux.set_diagnostic_reporter(Arc::new(move |message| {
            diagnostic_sink.lock().unwrap().push(message.to_string());
        })));

        record_trail_steps(&mux, steps);

        assert_eq!(trail_lines(&notes, "accepted location:"), steps, "one note per accepted step");
        assert_eq!(
            trail_lines(&diagnostics, "accepted"),
            0,
            "{steps} accepted steps wrote warnings: {:?}",
            diagnostics.lock().unwrap().first()
        );
        assert_eq!(trail_lines(&diagnostics, "refused"), 1, "the refusal is a diagnostic");
        assert_eq!(trail_lines(&notes, "refused"), 0, "a refusal is no routine record");
        drop(mux);
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// A frontend that installs no note sink loses no line: the routine records
/// go to its diagnostic sink, as before there were notes.
#[test]
fn location_step_notes_go_to_the_diagnostic_sink_when_there_is_no_note_sink() {
    let root = std::env::temp_dir()
        .join(format!("cmux-trail-notes-fallback-{}", crate::workspace_registry::new_uuid_v4()));
    let mux = open_persistent_test_mux("trail-notes-fallback", &root);
    let diagnostics = Arc::new(Mutex::new(Vec::<String>::new()));
    let sink = Arc::clone(&diagnostics);
    assert!(mux.set_diagnostic_reporter(Arc::new(move |message| {
        sink.lock().unwrap().push(message.to_string());
    })));

    record_trail_steps(&mux, 3);

    assert_eq!(trail_lines(&diagnostics, "accepted location:"), 3);
    assert_eq!(trail_lines(&diagnostics, "refused"), 1);
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}
