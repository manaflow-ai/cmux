use super::*;
use crate::resource::{
    FrontendProjectionPublicId, PanePublicId, ScreenPublicId, TabPublicId, WorkspacePublicId,
};

fn public_id<T>(
    prefix: &str,
    value: u128,
    parse: impl FnOnce(String) -> Result<T, crate::resource::ResourceError>,
) -> T {
    parse(format!("{prefix}_{value:032x}")).unwrap()
}

#[test]
fn retry_schedule_has_bounded_exponential_spacing() {
    let mut delay = JOURNAL_RETRY_INITIAL_DELAY;
    for expected in [100, 200, 400, 800, 1000, 1000] {
        assert_eq!(delay.as_millis(), expected);
        delay = next_journal_retry_delay(delay);
    }
    let mut nonretryable_delay = JOURNAL_NONRETRYABLE_RETRY_DELAY;
    for expected in [10, 20, 40, 80, 160, 320, 640, 1000, 1000] {
        assert_eq!(nonretryable_delay.as_millis(), expected);
        nonretryable_delay = next_nonretryable_retry_delay(nonretryable_delay);
    }
    assert_eq!(next_journal_retry_delay(Duration::MAX), JOURNAL_RETRY_MAX_DELAY);
    let remaining = Duration::from_millis(3);
    assert_eq!(JOURNAL_NONRETRYABLE_RETRY_DELAY.min(remaining), remaining);
}

#[test]
fn retry_wait_releases_mux_before_waiting() {
    let mux = Mux::new("journal-retry-wait-drop", crate::SurfaceOptions::default());
    let journal = mux.shared_journal_handle();
    let (released_tx, released_rx) = sync_channel(1);
    let (proceed_tx, proceed_rx) = sync_channel(1);
    let (done_tx, done_rx) = sync_channel(1);
    let waiter_mux = Arc::clone(&mux);
    let waiter = std::thread::spawn(move || {
        wait_for_journal_retry_after_release(waiter_mux, Duration::from_secs(60), || {
            released_tx.send(()).unwrap();
            proceed_rx.recv().unwrap();
        });
        done_tx.send(()).unwrap();
    });

    // Keep one caller-owned Arc so Mux::drop cannot wake the journal wait
    // while the test observes that the waiter released its own Arc.
    let released = released_rx.recv_timeout(Duration::from_secs(5)).is_ok();
    let strong_count = Arc::strong_count(&mux);

    let _ = proceed_tx.send(());
    journal.wake_waiters();
    let completed = done_rx.recv_timeout(Duration::from_secs(5)).is_ok();
    let joined = waiter.join().is_ok();

    assert!(released, "retry wait did not reach the release gate");
    assert_eq!(strong_count, 1, "retry wait retained the owning mux");
    assert!(completed, "retry wait did not return after its wake");
    assert!(joined, "retry wait thread panicked");
}

#[test]
fn frontend_events_are_durable_idempotent_and_stably_scoped() {
    let root = std::env::temp_dir().join(format!(
        "cmux-frontend-journal-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("frontend-journal", crate::SurfaceOptions::default(), &root).unwrap();
    let workspace_id = public_id("ws", 1, WorkspacePublicId::parse);
    let screen_id = public_id("screen", 2, ScreenPublicId::parse);
    let pane_id = public_id("pane", 3, PanePublicId::parse);
    let tab_id = public_id("tab", 4, TabPublicId::parse);
    let terminal_id = public_id("term", 5, TerminalPublicId::parse);
    let projection_id = public_id("projection", 6, FrontendProjectionPublicId::parse);
    let event = FrontendJournalEvent::Focus {
        event_id: "event_frontend_focus_test".into(),
        frontend_projection_id: projection_id.clone(),
        generation: "frontend_generation_1".into(),
        target: FrontendFocusTarget::Pane,
        workspace_id: Some(workspace_id.clone()),
        screen_id: Some(screen_id.clone()),
        pane_id: Some(pane_id.clone()),
        tab_id: Some(tab_id.clone()),
        content_id: Some(ContentPublicId::Terminal(terminal_id.clone())),
    };
    mux.journal_local_frontend_event(event.clone()).unwrap();
    mux.journal_local_frontend_event(event).unwrap();

    let records = mux.session_journal_after(0, 1024).unwrap().records;
    let records =
        records.iter().filter(|record| record.kind == "frontend.focus.changed").collect::<Vec<_>>();
    assert_eq!(records.len(), 1);
    let record = records[0];
    assert_eq!(record.sensitivity, crate::JournalSensitivity::Metadata);
    assert_eq!(record.replay, crate::JournalReplayPolicy::Advisory);
    assert_eq!(record.authority.as_ref().unwrap().role, "frontend.observer");
    for (kind, id) in [
        ("workspace", workspace_id.as_str()),
        ("screen", screen_id.as_str()),
        ("pane", pane_id.as_str()),
        ("tab", tab_id.as_str()),
        ("terminal", terminal_id.as_str()),
        ("frontend_projection", projection_id.as_str()),
    ] {
        assert!(record.subjects.iter().any(|subject| subject.kind == kind && subject.id == id));
    }
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn frontend_event_id_reuse_with_different_content_is_rejected() {
    let root = std::env::temp_dir().join(format!(
        "cmux-frontend-journal-conflict-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("frontend-journal-conflict", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let projection_id = public_id("projection", 7, FrontendProjectionPublicId::parse);
    let event = |cols| FrontendJournalEvent::Resize {
        event_id: "event_frontend_resize_conflict".into(),
        frontend_projection_id: projection_id.clone(),
        generation: "frontend_generation_1".into(),
        cols,
        rows: 24,
        cell_width: 8,
        cell_height: 16,
    };
    mux.journal_local_frontend_event(event(80)).unwrap();
    let error = mux.journal_local_frontend_event(event(81)).unwrap_err();
    assert!(error.to_string().contains("reused with different content"));
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn frontend_event_retry_after_segment_sealing_is_idempotent() {
    let root = std::env::temp_dir().join(format!(
        "cmux-frontend-journal-sealed-retry-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "frontend-journal-sealed-retry",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    let projection_id = public_id("projection", 8, FrontendProjectionPublicId::parse);
    let event = FrontendJournalEvent::Resize {
        event_id: "event_frontend_resize_sealed_retry".into(),
        frontend_projection_id: projection_id,
        generation: "frontend_generation_1".into(),
        cols: 80,
        rows: 24,
        cell_width: 8,
        cell_height: 16,
    };
    mux.journal_local_frontend_event(event.clone()).unwrap();
    let checkpoint =
        mux.create_journal_checkpoint("client_test", "frontend_sealed_checkpoint").unwrap();
    mux.seal_journal_segments(
        checkpoint.checkpoint.source_sequence,
        "client_test",
        "frontend_sealed_segment",
    )
    .unwrap();

    mux.journal_local_frontend_event(event).unwrap();
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    assert_eq!(
        records
            .iter()
            .filter(|record| record.event_id == "event_frontend_resize_sealed_retry")
            .count(),
        1
    );
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn shutdown_waits_for_queued_terminal_journal_output() {
    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-journal-shutdown-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("terminal-journal-shutdown", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let database_path = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database");
    let blocker = rusqlite::Connection::open(database_path).unwrap();
    blocker.execute_batch("BEGIN IMMEDIATE;").unwrap();
    let terminal_id = Arc::new(public_id("term", 12, TerminalPublicId::parse));
    mux.journal_terminal_output(
        terminal_id,
        Arc::from("shutdown-generation"),
        b"persist before shutdown returns".to_vec(),
    );

    let shutdown_mux = mux.clone();
    let (completed, completion) = sync_channel(1);
    let shutdown = std::thread::spawn(move || {
        shutdown_mux.shutdown();
        completed.send(()).unwrap();
    });
    assert!(
        completion.recv_timeout(Duration::from_millis(100)).is_err(),
        "shutdown returned before the queued journal write could commit"
    );
    blocker.execute_batch("ROLLBACK;").unwrap();
    completion.recv_timeout(Duration::from_secs(5)).unwrap();
    shutdown.join().unwrap();

    let records = mux.session_journal_after(0, 1024).unwrap().records;
    let output = records
        .iter()
        .find(|record| record.kind == "terminal.output")
        .expect("shutdown fenced queued terminal output");
    assert_eq!(
        output.terminal_output.as_deref(),
        Some(b"persist before shutdown returns".as_slice())
    );
    drop(blocker);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn retryable_sqlite_wait_releases_mux_before_backoff() {
    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-journal-retry-release-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "terminal-journal-retry-release",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    let database_path = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database");
    let blocker = rusqlite::Connection::open(database_path).unwrap();
    blocker.execute_batch("BEGIN IMMEDIATE;").unwrap();

    mux.journal_terminal_output(
        Arc::new(public_id("term", 16, TerminalPublicId::parse)),
        Arc::from("retry-release-generation"),
        b"retry while sqlite is locked".to_vec(),
    );

    let deadline = Instant::now() + Duration::from_secs(5);
    while Arc::strong_count(&mux) > 1 && Instant::now() < deadline {
        std::thread::yield_now();
    }
    assert_eq!(
        Arc::strong_count(&mux),
        1,
        "retryable SQLite backoff must not retain the owning Mux"
    );

    blocker.execute_batch("ROLLBACK;").unwrap();
    mux.flush_terminal_journal().unwrap();
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    assert!(records.iter().any(|record| {
        record.kind == "terminal.output"
            && record.terminal_output.as_deref() == Some(b"retry while sqlite is locked".as_slice())
    }));

    drop(blocker);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn shutdown_has_a_deadline_when_the_journal_stays_locked() {
    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-journal-locked-shutdown-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "terminal-journal-locked-shutdown",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let database_path = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database");
    let blocker = rusqlite::Connection::open(database_path).unwrap();
    blocker.execute_batch("BEGIN IMMEDIATE;").unwrap();
    mux.journal_terminal_output(
        Arc::new(public_id("term", 15, TerminalPublicId::parse)),
        Arc::from("locked-shutdown-generation"),
        b"blocked until the shutdown deadline".to_vec(),
    );

    let started = Instant::now();
    mux.shutdown();

    assert!(
        started.elapsed() < JOURNAL_DEADLINE_TEST_WAIT + Duration::from_secs(2),
        "a locked journal must not prevent shutdown forever"
    );
    assert!(
        mux.daemon_shutdown_requested(),
        "explicit shutdown must request daemon shutdown even when journal flush times out"
    );
    blocker.execute_batch("ROLLBACK;").unwrap();
    assert!(
        mux.flush_terminal_journal().is_err(),
        "later writes must fail after the explicit shutdown closed the journal"
    );
    drop(blocker);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn producer_receipt_and_sqlite_retries_share_one_deadline() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-producer-locked-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("journal-producer-locked", crate::SurfaceOptions::default(), &root)
            .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let database_path = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database");
    let blocker = rusqlite::Connection::open(database_path).unwrap();
    blocker.execute_batch("BEGIN IMMEDIATE;").unwrap();
    let ingress = crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"locked-producer-root",
            "root_session_id":"locked-producer-root",
            "parent_session_id":"locked-producer-root",
            "child_agent_id":"locked-producer-child",
            "message":"must return at the fixed deadline",
        }),
    )
    .unwrap();
    let (failed, failed_receiver) = sync_channel(1);
    mux.install_journal_failure_notifier_for_test(failed);

    let started = Instant::now();
    let error = mux
        .append_journal_ingress(&ingress, "client_locked_producer", "locked_producer_1")
        .unwrap_err();

    assert!(error.to_string().contains("timed out"));
    assert!(
        started.elapsed() < JOURNAL_DEADLINE_TEST_WAIT + Duration::from_secs(2),
        "a producer receipt must not wait without a limit"
    );
    assert!(failed_receiver.recv_timeout(Duration::from_millis(200)).is_err());
    assert!(
        !mux.daemon_shutdown_requested(),
        "a producer database lock must not stop live terminal hosts"
    );
    blocker.execute_batch("ROLLBACK;").unwrap();
    drop(blocker);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn producer_deadline_includes_registry_connection_admission() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-producer-registry-lock-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "journal-producer-registry-lock",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let locked_mux = mux.clone();
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    let blocker = std::thread::spawn(move || {
        locked_mux.hold_registry_connection_for_test(entered, release_receiver);
    });
    entered_receiver.recv().unwrap();
    let ingress = crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"registry-lock-root",
            "root_session_id":"registry-lock-root",
            "parent_session_id":"registry-lock-root",
            "child_agent_id":"registry-lock-child",
            "message":"registry-mutex-deadline-marker",
        }),
    )
    .unwrap();
    let (failed, failed_receiver) = sync_channel(1);
    mux.install_journal_failure_notifier_for_test(failed);

    let started = Instant::now();
    let error = mux
        .append_journal_ingress(&ingress, "client_registry_lock", "registry_lock_deadline_1")
        .unwrap_err();

    assert!(error.to_string().contains("timed out"));
    assert!(
        started.elapsed() < JOURNAL_DEADLINE_TEST_WAIT + Duration::from_secs(2),
        "registry connection admission must not outlive the producer deadline"
    );
    assert!(failed_receiver.recv_timeout(Duration::from_millis(200)).is_err());
    assert!(!mux.daemon_shutdown_requested());
    release.send(()).unwrap();
    blocker.join().unwrap();
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    assert!(
        records
            .iter()
            .all(|record| { record.correlation_id.as_deref() != Some("registry_lock_deadline_1") }),
        "a producer event must not commit after its mutex admission deadline"
    );
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn producer_deadline_prevents_a_late_transaction_commit() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-producer-commit-deadline-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "journal-producer-commit-deadline",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    mux.install_journal_before_commit_for_test(entered, release_receiver);
    let (failed, failed_receiver) = sync_channel(1);
    mux.install_journal_failure_notifier_for_test(failed);
    let ingress = crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"commit-deadline-root",
            "root_session_id":"commit-deadline-root",
            "parent_session_id":"commit-deadline-root",
            "child_agent_id":"commit-deadline-child",
            "message":"transaction-deadline-marker",
        }),
    )
    .unwrap();
    let producer_mux = mux.clone();
    let (result_sender, result_receiver) = sync_channel(1);
    let producer = std::thread::spawn(move || {
        result_sender
            .send(producer_mux.append_journal_ingress(
                &ingress,
                "client_commit_deadline",
                "commit_deadline_1",
            ))
            .unwrap();
    });
    entered_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let error = result_receiver
        .recv_timeout(JOURNAL_DEADLINE_TEST_WAIT + Duration::from_secs(1))
        .expect("producer must return at its fixed deadline")
        .unwrap_err();
    assert!(error.to_string().contains("timed out"));
    release.send(()).unwrap();
    producer.join().unwrap();
    assert!(failed_receiver.recv_timeout(Duration::from_millis(200)).is_err());
    assert!(!mux.daemon_shutdown_requested());
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    assert!(
        records
            .iter()
            .all(|record| { record.correlation_id.as_deref() != Some("commit_deadline_1") }),
        "a producer transaction must roll back after its deadline"
    );
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn producer_waits_for_an_admitted_commit_past_its_deadline() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-producer-admitted-commit-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "journal-producer-admitted-commit",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    mux.install_journal_after_commit_admission_for_test(entered, release_receiver);
    let ingress = crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"admitted-commit-root",
            "root_session_id":"admitted-commit-root",
            "parent_session_id":"admitted-commit-root",
            "child_agent_id":"admitted-commit-child",
            "message":"admitted-commit-marker",
        }),
    )
    .unwrap();
    let producer_mux = mux.clone();
    let (result_sender, result_receiver) = sync_channel(1);
    let producer = std::thread::spawn(move || {
        result_sender
            .send(producer_mux.append_journal_ingress(
                &ingress,
                "client_admitted_commit",
                "admitted_commit_1",
            ))
            .unwrap();
    });
    entered_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    assert!(
        result_receiver
            .recv_timeout(JOURNAL_DEADLINE_TEST_WAIT + Duration::from_millis(100))
            .is_err(),
        "an admitted commit must not report a timeout while its result is unknown"
    );
    release.send(()).unwrap();
    result_receiver.recv_timeout(Duration::from_secs(1)).unwrap().unwrap();
    producer.join().unwrap();
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    assert!(
        records
            .iter()
            .any(|record| { record.correlation_id.as_deref() == Some("admitted_commit_1") }),
        "the caller must observe success for the admitted durable commit"
    );
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn producer_bounds_an_admitted_commit_with_an_indeterminate_result() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-producer-indeterminate-commit-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "journal-producer-indeterminate-commit",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    mux.install_journal_after_commit_admission_for_test(entered, release_receiver);
    let ingress = crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"indeterminate-commit-root",
            "root_session_id":"indeterminate-commit-root",
            "parent_session_id":"indeterminate-commit-root",
            "child_agent_id":"indeterminate-commit-child",
            "message":"indeterminate-commit-marker",
        }),
    )
    .unwrap();
    let producer_mux = mux.clone();
    let (result_sender, result_receiver) = sync_channel(1);
    let producer = std::thread::spawn(move || {
        result_sender
            .send(producer_mux.append_journal_ingress(
                &ingress,
                "client_indeterminate_commit",
                "indeterminate_commit_1",
            ))
            .unwrap();
    });
    entered_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let started = Instant::now();
    let error = result_receiver
        .recv_timeout(
            JOURNAL_DEADLINE_TEST_WAIT
                .saturating_add(JOURNAL_COMMIT_RESULT_WAIT)
                .saturating_add(Duration::from_secs(1)),
        )
        .expect("an admitted commit must return an explicit bounded result")
        .unwrap_err();
    assert!(error.to_string().contains("outcome is indeterminate"));
    assert!(
        started.elapsed()
            < JOURNAL_DEADLINE_TEST_WAIT
                .saturating_add(JOURNAL_COMMIT_RESULT_WAIT)
                .saturating_add(Duration::from_secs(1)),
        "an admitted commit result must remain bounded"
    );
    let durable_epoch = mux.journal_event_epoch();
    release.send(()).unwrap();
    producer.join().unwrap();
    assert_ne!(
        mux.wait_for_journal_event(durable_epoch, Duration::from_secs(1)),
        durable_epoch,
        "an indeterminate admitted commit did not publish its durable result"
    );
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    assert!(
        records
            .iter()
            .any(|record| { record.correlation_id.as_deref() == Some("indeterminate_commit_1") }),
        "an indeterminate result must not claim that the admitted commit failed"
    );
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn shutdown_returns_when_an_admitted_commit_stays_blocked() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-admitted-shutdown-deadline-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "journal-admitted-shutdown-deadline",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    mux.install_journal_after_commit_admission_for_test(entered, release_receiver);
    let ingress = crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"admitted-shutdown-root",
            "root_session_id":"admitted-shutdown-root",
            "parent_session_id":"admitted-shutdown-root",
            "child_agent_id":"admitted-shutdown-child",
            "message":"admitted-shutdown-marker",
        }),
    )
    .unwrap();
    let producer_mux = mux.clone();
    let (producer_result, producer_result_receiver) = sync_channel(1);
    let producer = std::thread::spawn(move || {
        producer_result
            .send(producer_mux.append_journal_ingress(
                &ingress,
                "client_admitted_shutdown",
                "admitted_shutdown_1",
            ))
            .unwrap();
    });
    entered_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let shutdown_mux = mux.clone();
    let (shutdown_completed, shutdown_completion) = sync_channel(1);
    let shutdown = std::thread::spawn(move || {
        shutdown_mux.shutdown();
        shutdown_completed.send(()).unwrap();
    });
    let returned = shutdown_completion.recv_timeout(Duration::from_secs(5));

    release.send(()).unwrap();
    let result = producer_result_receiver.recv_timeout(Duration::from_secs(1)).unwrap();
    assert!(
        result.is_ok() || result.unwrap_err().to_string().contains("indeterminate"),
        "the admitted producer returned an invalid final result"
    );
    producer.join().unwrap();
    shutdown.join().unwrap();
    assert!(returned.is_ok(), "shutdown waited without a limit for an admitted commit");
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn shutdown_joins_terminal_readers_before_the_final_journal_fence() {
    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-reader-shutdown-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("terminal-reader-shutdown", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let surface =
        crate::Surface::spawn_for_test(1, crate::SurfaceOptions::default(), Arc::downgrade(&mux))
            .unwrap();
    let terminal_id = Arc::new(public_id("term", 13, TerminalPublicId::parse));
    let (release_reader, reader_release) = sync_channel(1);
    let reader_mux = mux.clone();
    let reader = std::thread::spawn(move || {
        reader_release.recv().unwrap();
        reader_mux.journal_terminal_output(
            terminal_id,
            Arc::from("delayed-reader-generation"),
            b"persist after reader shutdown starts".to_vec(),
        );
    });
    surface.install_terminal_reader_for_test(reader);
    mux.insert_surface_runtime_for_test(surface);

    let shutdown_mux = mux.clone();
    let (completed, completion) = sync_channel(1);
    let shutdown = std::thread::spawn(move || {
        shutdown_mux.shutdown();
        completed.send(()).unwrap();
    });
    assert!(
        completion.recv_timeout(Duration::from_millis(100)).is_err(),
        "shutdown returned before the terminal reader stopped"
    );
    release_reader.send(()).unwrap();
    completion.recv_timeout(Duration::from_secs(5)).unwrap();
    shutdown.join().unwrap();

    let records = mux.session_journal_after(0, 1024).unwrap().records;
    let output = records
        .iter()
        .find(|record| record.kind == "terminal.output")
        .expect("shutdown fenced delayed terminal reader output");
    assert_eq!(
        output.terminal_output.as_deref(),
        Some(b"persist after reader shutdown starts".as_slice())
    );
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn reader_timeout_preserves_the_active_update_before_closing_capture() {
    let mux = Mux::new("active-terminal-journal-update", crate::SurfaceOptions::default());
    let surface =
        crate::Surface::spawn_for_test(1, crate::SurfaceOptions::default(), Arc::downgrade(&mux))
            .unwrap();
    let reader_surface = surface.clone();
    let (active, active_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    let reader = std::thread::spawn(move || {
        let mut update = reader_surface
            .begin_terminal_journal_update_for_test()
            .expect("journal capture must be open");
        assert!(update.activate(), "active update reservation was revoked before mutation");
        active.send(()).unwrap();
        release_receiver.recv().unwrap();
        drop(update);
    });
    surface.install_terminal_reader_for_test(reader);
    active_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let finishing_surface = surface.clone();
    let (finished, finished_receiver) = sync_channel(1);
    let finisher = std::thread::spawn(move || {
        let gap =
            finishing_surface.finish_terminal_reader(Instant::now() + Duration::from_millis(10));
        finished.send(gap).unwrap();
    });
    assert!(
        finished_receiver.recv_timeout(Duration::from_millis(100)).is_err(),
        "shutdown discarded an active terminal update at its reader deadline"
    );
    release.send(()).unwrap();
    assert!(
        finished_receiver.recv_timeout(Duration::from_secs(1)).unwrap().is_none(),
        "a completed active update must not create an output gap"
    );
    assert!(
        surface.begin_terminal_journal_update_for_test().is_none(),
        "a late terminal update started after the shutdown capture fence"
    );
    finisher.join().unwrap();
}

#[test]
fn reader_timeout_revokes_a_pre_parse_reservation() {
    let mux = Mux::new("reserved-terminal-journal-update", crate::SurfaceOptions::default());
    let surface =
        crate::Surface::spawn_for_test(1, crate::SurfaceOptions::default(), Arc::downgrade(&mux))
            .unwrap();
    let mut reservation =
        surface.begin_terminal_journal_update_for_test().expect("journal capture must be open");
    let finishing_surface = surface.clone();
    let (finished, finished_receiver) = sync_channel(1);
    let finisher = std::thread::spawn(move || {
        let _ =
            finishing_surface.finish_terminal_reader(Instant::now() + Duration::from_millis(10));
        finished.send(()).unwrap();
    });

    finished_receiver.recv_timeout(Duration::from_secs(1)).unwrap();
    assert!(
        !reservation.activate(),
        "a blocked read reservation became active after the shutdown fence"
    );
    drop(reservation);
    finisher.join().unwrap();
}

#[test]
fn shutdown_uses_one_terminal_reader_deadline_for_all_surfaces() {
    let mux = Mux::new("shared-terminal-reader-deadline", crate::SurfaceOptions::default());
    let mut releases = Vec::new();
    for id in 1..=4 {
        let surface = crate::Surface::spawn_for_test(
            id,
            crate::SurfaceOptions::default(),
            Arc::downgrade(&mux),
        )
        .unwrap();
        let (release, release_receiver) = sync_channel(1);
        let reader = std::thread::spawn(move || release_receiver.recv().unwrap());
        surface.install_terminal_reader_for_test(reader);
        mux.insert_surface_runtime_for_test(surface);
        releases.push(release);
    }

    let started = Instant::now();
    mux.shutdown();

    assert!(
        started.elapsed() < Duration::from_secs(3),
        "terminal reader shutdown applied its deadline once per surface"
    );
    for release in releases {
        release.send(()).unwrap();
    }
}

#[cfg(unix)]
#[test]
fn shutdown_is_bounded_when_a_descendant_keeps_the_pty_open() {
    use std::os::unix::fs::OpenOptionsExt as _;

    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-descendant-shutdown-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let descendant_pid_path = root.join("descendant.pid");
    let release_gate_path = root.join("descendant.release");
    let release_ready_path = root.join("descendant.release-ready");
    let release_ready_signal_path = root.join("descendant.release-signal");
    let mux = Mux::open_persistent(
        "terminal-descendant-shutdown",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    let release_gate_path_c = std::ffi::CString::new(std::os::unix::ffi::OsStrExt::as_bytes(
        release_gate_path.as_os_str(),
    ))
    .unwrap();
    assert_eq!(
        unsafe { libc::mkfifo(release_gate_path_c.as_ptr(), 0o600) },
        0,
        "failed to create descendant release gate: {}",
        io::Error::last_os_error()
    );
    let release_gate_reader = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&release_gate_path)
        .unwrap();
    let mut release_gate =
        std::fs::OpenOptions::new().write(true).open(&release_gate_path).unwrap();
    let release_ready_signal_path_c = std::ffi::CString::new(
        std::os::unix::ffi::OsStrExt::as_bytes(release_ready_signal_path.as_os_str()),
    )
    .unwrap();
    assert_eq!(
        unsafe { libc::mkfifo(release_ready_signal_path_c.as_ptr(), 0o600) },
        0,
        "failed to create descendant readiness signal: {}",
        io::Error::last_os_error()
    );
    let release_ready_signal_reader = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&release_ready_signal_path)
        .unwrap();
    let release_ready_signal_writer =
        std::fs::OpenOptions::new().write(true).open(&release_ready_signal_path).unwrap();
    let surface = crate::Surface::spawn(
        1,
        crate::SurfaceOptions {
            command: Some(vec![
                "/bin/sh".into(),
                "-c".into(),
                "stty -echo; printf input-ready; read ready; /bin/sh -c 'exec 3<\"$1\" || exit 1; : > \"$2\" || exit 1; printf \"\\n\" > \"$3\" || exit 1; read release <&3' cmux-descendant \"$2\" \"$3\" \"$4\" & echo $! > \"$1\"; read ready_signal < \"$4\" || exit 1; printf detached-ready; exit 0".into(),
                "cmux-shutdown-test".into(),
                descendant_pid_path.to_string_lossy().into_owned(),
                release_gate_path.to_string_lossy().into_owned(),
                release_ready_path.to_string_lossy().into_owned(),
                release_ready_signal_path.to_string_lossy().into_owned(),
            ]),
            ..crate::SurfaceOptions::default()
        },
        Arc::downgrade(&mux),
    )
    .unwrap();
    mux.insert_surface_runtime_for_test(surface.clone());

    let ready_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let observed = surface.terminal_stream_revision().unwrap();
        if surface
            .with_terminal(|term| term.viewport_text().unwrap().contains("input-ready"))
            .unwrap()
        {
            break;
        }
        assert!(
            surface
                .wait_for_terminal_stream_change(observed, Some(ready_deadline))
                .unwrap()
                .is_some(),
            "descendant fixture did not become ready"
        );
    }
    surface.write_bytes(b"ready\n").unwrap();
    loop {
        let observed = surface.terminal_stream_revision().unwrap();
        if surface
            .with_terminal(|term| term.viewport_text().unwrap().contains("detached-ready"))
            .unwrap()
        {
            break;
        }
        assert!(
            surface
                .wait_for_terminal_stream_change(observed, Some(ready_deadline))
                .unwrap()
                .is_some(),
            "descendant fixture did not publish its pid"
        );
    }
    assert!(
        !std::fs::read_to_string(&descendant_pid_path).unwrap().trim().is_empty(),
        "descendant fixture did not publish its pid"
    );
    assert!(release_ready_path.exists(), "descendant did not open the release gate");

    let started = Instant::now();
    mux.shutdown();
    assert!(
        started.elapsed() < Duration::from_secs(3),
        "shutdown waited without a bound for a descendant-held PTY"
    );

    io::Write::write_all(&mut release_gate, b"release\n").unwrap();
    drop(release_gate);
    drop(release_gate_reader);
    drop(release_ready_signal_writer);
    drop(release_ready_signal_reader);
    assert!(
        surface.wait_for_terminal_reader_for_test(Instant::now() + Duration::from_secs(5)),
        "terminal reader did not finish after the descendant release"
    );
    assert!(surface.is_dead(), "terminal reader did not stop after descendant cleanup");
    drop(surface);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn terminal_output_survives_a_short_nonretryable_writer_failure() {
    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-journal-writer-retry-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "terminal-journal-writer-retry",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    let database_path = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database");
    let injector = rusqlite::Connection::open(database_path).unwrap();
    injector
        .execute_batch(
            "CREATE TRIGGER reject_test_terminal_output
                 BEFORE INSERT ON session_journal
                 WHEN NEW.kind = 'terminal.output'
                 BEGIN
                   SELECT RAISE(ABORT, 'injected terminal journal failure');
                 END;",
        )
        .unwrap();

    let (failure_observed, failure_observed_receiver) = sync_channel(1);
    let (retry, retry_receiver) = sync_channel(1);
    mux.install_journal_nonretryable_failure_hook_for_test(failure_observed, retry_receiver);
    let terminal_id = Arc::new(public_id("term", 11, TerminalPublicId::parse));
    mux.journal_terminal_output(
        terminal_id.clone(),
        Arc::from("writer-retry-generation"),
        b"must survive retry".to_vec(),
    );
    failure_observed_receiver.recv_timeout(Duration::from_secs(5)).unwrap();
    injector.execute_batch("DROP TRIGGER reject_test_terminal_output;").unwrap();
    retry.send(()).unwrap();
    mux.flush_terminal_journal().unwrap();

    let records = mux.session_journal_after(0, 1024).unwrap().records;
    let output = records
        .iter()
        .find(|record| record.kind == "terminal.output")
        .expect("terminal output retained across writer recovery");
    assert_eq!(output.terminal_output.as_deref(), Some(b"must survive retry".as_slice()));
    assert!(
        output
            .subjects
            .iter()
            .any(|subject| { subject.kind == "terminal" && subject.id == terminal_id.as_str() })
    );

    drop(injector);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

/// A record nobody waits on that the store rejects every time is dropped alone (JOURNAL STALL
/// DESIGN (iii)/(iv)): the barrier behind it commits, the daemon keeps running, later records are
/// admitted, and the terminal's next record comes after a `journal_commit_failed` gap marker that
/// stands for the dropped one. Before, the writer stopped for good ("failed permanently").
#[test]
fn a_permanently_rejected_terminal_record_is_dropped_alone_and_owes_a_marker() {
    let root = std::env::temp_dir().join(format!(
        "cmux-terminal-journal-writer-terminal-failure-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = Mux::open_persistent(
        "terminal-journal-writer-terminal-failure",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    let database_path = std::fs::read_dir(&root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database");
    let injector = rusqlite::Connection::open(database_path).unwrap();
    injector
        .execute_batch(
            "CREATE TRIGGER reject_permanent_test_terminal_output
                 BEFORE INSERT ON session_journal
                 WHEN NEW.kind = 'terminal.output'
                 BEGIN
                   SELECT RAISE(ABORT, 'injected permanent terminal journal failure');
                 END;",
        )
        .unwrap();
    let terminal = Arc::new(public_id("term", 14, TerminalPublicId::parse));
    let generation: Arc<str> = Arc::from("permanent-writer-failure-generation");
    mux.journal_terminal_output(terminal.clone(), generation.clone(), b"cannot commit".to_vec());

    let started = Instant::now();
    let flushed = mux.flush_terminal_journal();

    assert!(flushed.is_ok(), "the barrier behind the dropped record failed: {:?}", flushed.err());
    assert!(started.elapsed() < Duration::from_secs(3));
    assert!(
        !mux.daemon_shutdown_requested(),
        "a permanent output gap must not stop live terminal hosts"
    );
    assert!(
        mux.try_journal_terminal_output(terminal.clone(), generation.clone(), 42, b"x".to_vec())
            .is_ok(),
        "later output is admitted after a dropped record"
    );
    injector.execute_batch("DROP TRIGGER reject_permanent_test_terminal_output;").unwrap();
    mux.journal_terminal_resize(terminal.clone(), generation, 90, 30, 8, 16);
    mux.flush_terminal_journal().unwrap();
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    let kinds = records
        .iter()
        .filter(|record| record.subjects.iter().any(|subject| subject.id == terminal.as_str()))
        .filter(|record| record.kind != "terminal.output")
        .map(|record| {
            (record.kind.clone(), record.payload["reason"].as_str().unwrap_or("").to_string())
        })
        .collect::<Vec<_>>();
    assert_eq!(
        kinds,
        [
            ("terminal.output.gap".to_string(), "journal_commit_failed".to_string()),
            ("terminal.resized".to_string(), String::new()),
        ],
        "the dropped record's marker comes before the terminal's next record"
    );
    drop(injector);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn terminal_output_is_chunked_before_entering_the_bounded_queue() {
    let (sender, receivers) = JournalIngressSender::new(true);
    let receivers = receivers.unwrap();
    let terminal_id = Arc::new(public_id("term", 9, TerminalPublicId::parse));
    let bytes = (0..TERMINAL_OUTPUT_INGRESS_BYTES * 2 + 17)
        .map(|index| u8::try_from(index % 251).unwrap())
        .collect::<Vec<_>>();
    sender.send(JournalIngressEvent::TerminalOutput {
        terminal_id,
        generation: Arc::from("chunking-generation"),
        occurred_at_ms: 42,
        bytes: bytes.clone(),
    });

    let mut rebuilt = Vec::new();
    for expected_len in [TERMINAL_OUTPUT_INGRESS_BYTES, TERMINAL_OUTPUT_INGRESS_BYTES, 17] {
        let queued = receivers.terminal.recv().unwrap();
        let JournalIngressEvent::TerminalOutput { bytes, occurred_at_ms, .. } = queued.event else {
            panic!("expected terminal output")
        };
        assert_eq!(bytes.len(), expected_len);
        assert!(
            bytes.capacity() <= TERMINAL_OUTPUT_INGRESS_BYTES,
            "one small queued chunk retained the complete ingress allocation"
        );
        assert_eq!(occurred_at_ms, 42);
        rebuilt.extend_from_slice(&bytes);
    }
    assert_eq!(rebuilt, bytes);
    assert!(receivers.terminal.try_recv().is_err());
}

#[test]
fn closed_ingress_rejects_late_terminal_and_durable_events() {
    let (sender, _receivers) = JournalIngressSender::new(true);
    sender.close_and_join().unwrap();
    let terminal_id = Arc::new(public_id("term", 15, TerminalPublicId::parse));

    assert!(matches!(
        sender.try_send(JournalIngressEvent::TerminalOutput {
            terminal_id,
            generation: Arc::from("closed-ingress-generation"),
            occurred_at_ms: 44,
            bytes: b"too late".to_vec(),
        }),
        Err(JournalIngressTrySendError::Failed { error, .. })
            if error.contains("admission is closed")
    ));
    assert!(
        sender
            .send_durable(JournalIngressEvent::TerminalBarrier)
            .unwrap_err()
            .to_string()
            .contains("admission is closed")
    );
}

#[test]
fn shutdown_closes_admission_while_a_terminal_producer_waits_for_space() {
    let (sender, receivers) = JournalIngressSender::new(true);
    let receivers = receivers.unwrap();
    let sender = Arc::new(sender);
    let terminal_id = Arc::new(public_id("term", 16, TerminalPublicId::parse));
    for index in 0..JOURNAL_TERMINAL_QUEUE_CAPACITY {
        sender.send(JournalIngressEvent::TerminalResize {
            terminal_id: terminal_id.clone(),
            generation: Arc::from("blocked-admission-generation"),
            occurred_at_ms: u64::try_from(index).unwrap(),
            cols: 80,
            rows: 24,
            cell_width: 8,
            cell_height: 16,
        });
    }
    let (queue_full, queue_full_receiver) = sync_channel(1);
    sender.install_enqueue_full_notifier_for_test(queue_full);
    let blocked_sender = sender.clone();
    let blocked_terminal = terminal_id;
    let blocked = std::thread::spawn(move || {
        blocked_sender.send(JournalIngressEvent::TerminalResize {
            terminal_id: blocked_terminal,
            generation: Arc::from("blocked-admission-generation"),
            occurred_at_ms: u64::MAX,
            cols: 81,
            rows: 25,
            cell_width: 8,
            cell_height: 16,
        });
    });
    queue_full_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let shutdown_sender = sender;
    let (shutdown_completion, shutdown_completed) = sync_channel(1);
    let shutdown = std::thread::spawn(move || {
        shutdown_completion
            .send(shutdown_sender.close_and_join_until(Instant::now() + Duration::from_millis(100)))
            .unwrap();
    });
    let returned = shutdown_completed.recv_timeout(Duration::from_secs(1));
    assert!(
        returned.is_ok(),
        "shutdown waited on a terminal producer that held the admission lock"
    );
    returned.unwrap().unwrap();
    blocked.join().unwrap();
    shutdown.join().unwrap();

    let queued = (0..JOURNAL_TERMINAL_QUEUE_CAPACITY)
        .map(|_| receivers.terminal.recv().unwrap())
        .collect::<Vec<_>>();
    assert!(
        queued.iter().all(|queued| matches!(
            &queued.event,
            JournalIngressEvent::TerminalResize { occurred_at_ms, .. }
                if *occurred_at_ms != u64::MAX
        )),
        "the event waiting outside the admission fence must not enter after close"
    );
    assert!(receivers.terminal.try_recv().is_err());
}

#[test]
fn writer_shutdown_deadline_detaches_a_stalled_writer() {
    let (sender, _receivers) = JournalIngressSender::new(true);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    let (completed, completion_receiver) = sync_channel(1);
    let writer = JournalWriter::spawn("stalled-journal-writer-test", move || {
        entered.send(()).unwrap();
        release_receiver.recv().unwrap();
        completed.send(()).unwrap();
    })
    .unwrap();
    *sender.writer.lock().recover_poison() = JournalWriterOwner::Running(writer);
    entered_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let deadline = Instant::now() + Duration::from_millis(100);
    let started = Instant::now();
    let error = sender.close_and_join_until(deadline).unwrap_err();

    assert!(error.to_string().contains("did not stop within"));
    assert!(started.elapsed() < Duration::from_secs(1));
    release.send(()).unwrap();
    completion_receiver.recv_timeout(Duration::from_secs(1)).unwrap();
}

#[test]
fn concurrent_writer_close_waits_for_the_shared_join_result() {
    let (sender, _receivers) = JournalIngressSender::new(true);
    let sender = Arc::new(sender);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    sender
        .spawn_writer("shared-journal-close-test", move || {
            entered.send(()).unwrap();
            release_receiver.recv().unwrap();
        })
        .unwrap();
    entered_receiver.recv_timeout(Duration::from_secs(1)).unwrap();

    let start = Arc::new(std::sync::Barrier::new(3));
    let (completed, completion_receiver) = sync_channel(2);
    let closers = (0..2)
        .map(|_| {
            let sender = sender.clone();
            let start = start.clone();
            let completed = completed.clone();
            std::thread::spawn(move || {
                start.wait();
                completed.send(sender.close_and_join()).unwrap();
            })
        })
        .collect::<Vec<_>>();
    start.wait();

    assert!(
        completion_receiver.recv_timeout(Duration::from_millis(100)).is_err(),
        "a concurrent closer returned before the journal writer stopped"
    );
    release.send(()).unwrap();
    for _ in 0..2 {
        completion_receiver.recv_timeout(Duration::from_secs(1)).unwrap().unwrap();
    }
    for closer in closers {
        closer.join().unwrap();
    }
}

#[test]
fn duplicate_writer_is_rejected_before_its_thread_starts() {
    let (sender, _receivers) = JournalIngressSender::new(true);
    let (release, release_receiver) = sync_channel(1);
    sender
        .spawn_writer("owned-journal-writer-test", move || {
            release_receiver.recv().unwrap();
        })
        .unwrap();

    let duplicate_started = Arc::new(AtomicBool::new(false));
    let duplicate_observer = duplicate_started.clone();
    let error = sender
        .spawn_writer("duplicate-journal-writer-test", move || {
            duplicate_observer.store(true, Ordering::Release);
        })
        .unwrap_err();

    assert!(error.to_string().contains("already installed"));
    assert!(
        !duplicate_started.load(Ordering::Acquire),
        "a rejected writer must not start and detach"
    );
    release.send(()).unwrap();
    sender.close_and_join().unwrap();
}

#[test]
fn mux_drop_joins_its_journal_writer() {
    let mux = Mux::new("journal-writer-drop-owner", crate::SurfaceOptions::default());
    let weak = Arc::downgrade(&mux);
    let writer_finished = Arc::new(AtomicBool::new(false));
    let writer_observer = writer_finished.clone();
    mux.spawn_journal_writer("mux-drop-journal-writer-test", move || {
        while weak.upgrade().is_some() {
            std::thread::yield_now();
        }
        writer_observer.store(true, Ordering::Release);
    })
    .unwrap();

    drop(mux);

    assert!(
        writer_finished.load(Ordering::Acquire),
        "Mux::drop returned before its journal writer stopped"
    );
}

#[test]
fn writer_that_drops_the_last_mux_owner_hands_off_its_self_join() {
    let mux = Mux::new("journal-writer-self-drop", crate::SurfaceOptions::default());
    let writer_mux = mux.clone();
    let (release, release_receiver) = sync_channel(1);
    let (completed, completion_receiver) = sync_channel(1);
    mux.spawn_journal_writer("mux-self-drop-journal-writer-test", move || {
        release_receiver.recv().unwrap();
        drop(writer_mux);
        completed.send(()).unwrap();
    })
    .unwrap();

    drop(mux);
    release.send(()).unwrap();

    completion_receiver
        .recv_timeout(Duration::from_millis(500))
        .expect("journal writer waited for its own completion during Mux::drop");
}

#[test]
fn mux_shutdown_completes_receipts_left_in_ingress_queues() {
    let (sender, receivers) = JournalIngressSender::new(true);
    let receivers = receivers.expect("journal receivers");
    let (completion_sender, completion_receiver) = sync_channel(1);
    let deadline = Instant::now() + JOURNAL_DURABLE_WAIT;
    let queued = QueuedJournalEvent {
        event: JournalIngressEvent::TerminalBarrier,
        completion: Some(JournalIngressCompletion::Durable {
            sender: completion_sender,
            deadline,
            commit_fence: Arc::new(AtomicU8::new(COMMIT_PENDING)),
        }),
    };
    receivers.state.stats.enqueued(JournalLane::Terminal);
    sender.terminal_sender.as_ref().unwrap().try_send(queued).unwrap();
    receivers.state.stats.enqueued(JournalLane::Durable);
    sender
        .durable_sender
        .as_ref()
        .unwrap()
        .try_send(QueuedJournalEvent {
            event: JournalIngressEvent::TerminalBarrier,
            completion: None,
        })
        .unwrap();

    complete_queued_error(&receivers, "session journal stopped");

    let result = completion_receiver.recv_timeout(Duration::from_millis(100)).unwrap();
    assert!(result.is_err(), "shutdown must resolve queued durable receipts");
    let snapshot = receivers.state.stats.snapshot();
    assert_eq!((snapshot.terminal_queued, snapshot.durable_queued), (0, 0));
}

#[test]
fn failed_admission_fence_blocks_enqueue_after_shutdown_drain() {
    let (sender, receivers) = JournalIngressSender::new(true);
    let receivers = receivers.expect("journal receivers");
    let _admission = receivers.state.enqueue_admission.lock().recover_poison();
    let terminal_id = Arc::new(public_id("term", 13, TerminalPublicId::parse));
    let enqueue = std::thread::spawn(move || {
        sender.try_send(JournalIngressEvent::TerminalOutput {
            terminal_id,
            generation: Arc::from("shutdown-fence"),
            occurred_at_ms: 1,
            bytes: b"must not enqueue".to_vec(),
        })
    });

    let failure = receivers.state.fail("session journal stopped".into());
    complete_queued_error(&receivers, &failure);
    drop(_admission);
    let result = enqueue.join().expect("admission sender must not panic");
    assert!(matches!(result, Err(JournalIngressTrySendError::Failed { .. })));
    let snapshot = receivers.state.stats.snapshot();
    assert_eq!((snapshot.terminal_queued, snapshot.durable_queued), (0, 0));
}

#[test]
fn saturated_durable_ingress_does_not_block_terminal_output() {
    let (sender, receivers) = JournalIngressSender::new(true);
    let receivers = receivers.unwrap();
    let durable = sender.durable_sender.as_ref().unwrap();
    for _ in 0..JOURNAL_DURABLE_QUEUE_CAPACITY {
        durable
            .try_send(QueuedJournalEvent {
                event: JournalIngressEvent::TerminalBarrier,
                completion: None,
            })
            .unwrap();
    }

    let terminal_id = Arc::new(public_id("term", 12, TerminalPublicId::parse));
    let enqueue = std::thread::spawn(move || {
        sender.send(JournalIngressEvent::TerminalOutput {
            terminal_id,
            generation: Arc::from("isolated-terminal-lane"),
            occurred_at_ms: 43,
            bytes: b"still-responsive".to_vec(),
        });
    });
    let queued = receivers
        .terminal
        .recv_timeout(Duration::from_millis(100))
        .expect("terminal output must use an ingress lane isolated from durable producers");
    assert!(matches!(queued.event, JournalIngressEvent::TerminalOutput { .. }));
    enqueue.join().unwrap();
}

#[test]
fn durable_batches_are_bounded_by_resident_payload_bytes() {
    let (sender, receivers) = JournalIngressSender::new(true);
    let receivers = receivers.unwrap();
    let ingress = crate::JournalIngress {
        producer_id: "batch_probe".into(),
        manifest_version: 1,
        kind: "batch.probe".into(),
        schema_version: 1,
        occurred_at_ms: None,
        subjects: Vec::new(),
        sensitivity: None,
        payload: serde_json::json!({"blob":"x".repeat(1024 * 1024)}),
        causation_id: None,
        correlation_id: None,
    };
    let validated = crate::journal_kernel::ValidatedJournalIngress {
        class: crate::JournalClass::Observation,
        replay: crate::JournalReplayPolicy::Advisory,
        sensitivity: crate::JournalSensitivity::Metadata,
    };
    for index in 0..9 {
        sender
            .durable_sender
            .as_ref()
            .unwrap()
            .try_send(QueuedJournalEvent {
                event: JournalIngressEvent::Producer {
                    ingress: ingress.clone(),
                    validated,
                    origin: "batch_probe".into(),
                    idempotency_key: format!("batch_probe_{index}"),
                },
                completion: None,
            })
            .unwrap();
    }

    let batch = receive_batch(&receivers).unwrap();
    assert_eq!(batch.len(), 8);
    assert_eq!(receivers.durable.try_iter().count(), 1);
}

#[test]
fn durable_receipt_makes_exact_subject_index_immediately_readable() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-subject-receipt-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("journal-subject-receipt", crate::SurfaceOptions::default(), &root)
            .unwrap();
    for index in 0..32 {
        let ingress = crate::agent_hook_journal_ingress(
            "codex",
            "SubagentStop",
            None,
            serde_json::json!({
                "session_id":"receipt-root",
                "root_session_id":"receipt-root",
                "parent_session_id":"receipt-root",
                "child_agent_id":format!("receipt-child-{index}"),
                "message":format!("receipt-marker-{index}"),
            }),
        )
        .unwrap();
        let subject =
            ingress.subjects.iter().find(|subject| subject.kind == "agent_tree").cloned().unwrap();
        let commit = mux
            .append_journal_ingress(
                &ingress,
                "client_subject_receipt",
                &format!("subject_receipt_{index}"),
            )
            .unwrap();
        let reader = mux.session_journal_reader().unwrap().unwrap();
        let page = reader.after_subjects(commit.sequence.saturating_sub(1), 1, &[subject]).unwrap();
        assert_eq!(
            page.records.first().map(|record| record.sequence),
            Some(commit.sequence),
            "durable receipt {index} returned before its subject index was readable"
        );
    }
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
#[ignore = "manual release-mode end-to-end journal ingress probe"]
fn terminal_output_ingress_throughput_probe() {
    const CHUNKS: usize = 1_024;
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-ingress-throughput-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("journal-ingress-throughput", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let terminal_id = Arc::new(public_id("term", 10, TerminalPublicId::parse));
    let generation: Arc<str> = Arc::from("ingress-throughput-generation");
    let mut chunk = vec![b'x'; TERMINAL_OUTPUT_INGRESS_BYTES];
    chunk[TERMINAL_OUTPUT_INGRESS_BYTES - 17..].copy_from_slice(b"terminal-output\r\n");
    let started = Instant::now();
    for _ in 0..CHUNKS {
        mux.journal_terminal_output(terminal_id.clone(), generation.clone(), chunk.clone());
    }
    mux.flush_terminal_journal().unwrap();
    let elapsed = started.elapsed();
    let byte_count = CHUNKS * TERMINAL_OUTPUT_INGRESS_BYTES;
    let mebibytes_per_second = byte_count as f64 / (1024.0 * 1024.0) / elapsed.as_secs_f64();
    eprintln!(
        "terminal journal ingress: {} MiB in {elapsed:?}, {mebibytes_per_second:.1} MiB/s",
        byte_count / (1024 * 1024)
    );
    assert!(
        mebibytes_per_second >= 20.0,
        "terminal journal ingress regressed: {mebibytes_per_second:.1} MiB/s"
    );

    let mut sequence = 0;
    let mut stored_bytes = 0;
    loop {
        let page = mux.session_journal_after(sequence, 1_024).unwrap();
        for record in page.records {
            sequence = record.sequence;
            stored_bytes += record.terminal_output.as_ref().map_or(0, |bytes| bytes.len());
        }
        if sequence >= page.head_sequence {
            break;
        }
    }
    assert_eq!(stored_bytes, byte_count);
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

/// Agent hook events through the journal writer, one producer and sixteen at
/// once: what the registry costs per hook (each call waits for its receipt).
#[test]
#[ignore = "manual release-mode agent hook journal probe"]
fn agent_hook_ingress_throughput_probe() {
    // `CMUX_PROBE_HOOKS` sets the serial count (a profiler needs a longer run).
    let serial_count = std::env::var("CMUX_PROBE_HOOKS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(2_000);
    const THREADS: usize = 16;
    const PER_THREAD: usize = 250;
    let root = std::env::temp_dir().join(format!(
        "cmux-agent-hook-throughput-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("agent-hook-throughput", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let hook = |thread: usize, index: usize| {
        crate::agent_hook_journal_ingress(
            "codex",
            "PreToolUse",
            None,
            serde_json::json!({
                "session_id":format!("probe-session-{thread}"),
                "tool_name":"Bash",
                "tool_input":{"command":format!("echo {index}")},
            }),
        )
        .unwrap()
    };
    fn registry_files(dir: &std::path::Path, out: &mut Vec<std::path::PathBuf>) {
        for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let path = entry.path();
            if path.is_dir() {
                registry_files(&path, out);
            } else if path.file_name().is_some_and(|name| name == "workspace-registry.sqlite3") {
                out.push(path);
            }
        }
    }
    let schema_version = || {
        let mut files = Vec::new();
        registry_files(&root, &mut files);
        files
            .iter()
            .map(|path| {
                rusqlite::Connection::open(path)
                    .unwrap()
                    .query_row("PRAGMA schema_version", [], |row| row.get::<_, i64>(0))
                    .unwrap()
            })
            .collect::<Vec<_>>()
    };
    let schema_before = schema_version();
    let mut serial = Vec::with_capacity(serial_count);
    let started = Instant::now();
    for index in 0..serial_count {
        let ingress = hook(0, index);
        let call = Instant::now();
        mux.append_journal_ingress(&ingress, "client_probe", &format!("probe_serial_{index}"))
            .unwrap();
        serial.push(call.elapsed());
    }
    let serial_elapsed = started.elapsed();
    serial.sort();
    eprintln!(
        "agent hook serial: {serial_count} in {serial_elapsed:?}, {:.0}/s, p50 {:?} p95 {:?}",
        serial_count as f64 / serial_elapsed.as_secs_f64(),
        serial[serial_count / 2],
        serial[serial_count * 95 / 100],
    );
    eprintln!(
        "agent hook schema_version before {schema_before:?} after serial {:?}",
        schema_version()
    );
    let started = Instant::now();
    std::thread::scope(|scope| {
        for thread in 0..THREADS {
            let mux = &mux;
            scope.spawn(move || {
                for index in 0..PER_THREAD {
                    let ingress = hook(thread + 1, index);
                    mux.append_journal_ingress(
                        &ingress,
                        "client_probe",
                        &format!("probe_{thread}_{index}"),
                    )
                    .unwrap();
                }
            });
        }
    });
    let concurrent_elapsed = started.elapsed();
    eprintln!(
        "agent hook concurrent: {} in {concurrent_elapsed:?}, {:.0}/s",
        THREADS * PER_THREAD,
        (THREADS * PER_THREAD) as f64 / concurrent_elapsed.as_secs_f64(),
    );
    if let Some(stats) = mux.journal_writer_stats() {
        eprintln!("agent hook writer: {stats:?}");
    }
    drop(mux);
    std::fs::remove_dir_all(root).unwrap();
}

fn stall_probe_ingress(key: &str) -> crate::JournalIngress {
    crate::agent_hook_journal_ingress(
        "codex",
        "SubagentStop",
        None,
        serde_json::json!({
            "session_id":"stall-root",
            "root_session_id":"stall-root",
            "parent_session_id":"stall-root",
            "child_agent_id":"stall-child",
            "message":key,
        }),
    )
    .unwrap()
}

/// JOURNAL STALL: a statement runs until the deadline's own SQLite interrupt ("Error code 9")
/// stops it, under an append that waits. The waiter gets its timeout; the writer stays alive.
#[test]
fn a_real_deadline_interrupt_under_a_waiter_keeps_the_writer() {
    let root = std::env::temp_dir().join(format!(
        "cmux-journal-interrupt-waiter-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux =
        Mux::open_persistent("journal-interrupt-waiter", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let (failed, failed_receiver) = sync_channel(1);
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    mux.install_journal_failure_notifier_for_test(failed);
    mux.install_journal_statement_until_deadline_for_test();
    let first =
        mux.append_journal_ingress(&stall_probe_ingress("first"), "client_i", "interrupt_1");
    let first = first.map(|_| ()).map_err(|error| format!("{error:#}"));
    assert!(
        // The statement and the waiter end at the same deadline: on a busy machine the waiter can
        // see its own bound before the interrupt's answer.
        first
            .as_ref()
            .is_err_and(|error| error.contains("interrupted") || error.contains("timed out")),
        "the waiter gets a timeout at the deadline: {first:?}"
    );
    // The writer answers this one only after the interrupted statement ended.
    let second =
        mux.append_journal_ingress(&stall_probe_ingress("second"), "client_i", "interrupt_2");
    let stored = failed_receiver.try_recv();
    assert!(stored.is_err(), "the interrupt stored a writer failure: {stored:?}");
    assert!(second.is_ok(), "the append after the interrupt failed: {:?}", second.err());
    drop(mux);
    let _ = std::fs::remove_dir_all(root);
}

fn stall_test_root(name: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "cmux-{name}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ))
}

fn stall_test_database(root: &std::path::Path) -> std::path::PathBuf {
    std::fs::read_dir(root)
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.path().join("workspace-registry.sqlite3"))
        .find(|path| path.is_file())
        .expect("persistent journal database")
}

/// JOURNAL STALL (ii): a commit slower than its deadline once, which then ends in an error that
/// is not contention (a store error, not the deadline's interrupt). The writer must not stop for
/// good: the output nobody waits on is kept and commits on the next try, no failure is stored,
/// and later appends are durable.
#[test]
fn a_store_error_after_a_late_commit_keeps_the_writer() {
    let root = stall_test_root("journal-stall-store-error");
    let mux =
        Mux::open_persistent("journal-stall-store-error", crate::SurfaceOptions::default(), &root)
            .unwrap();
    let terminal = Arc::new(public_id("term", 31, TerminalPublicId::parse));
    let (failed, failed_receiver) = sync_channel(1);
    mux.set_journal_durable_wait_for_test(JOURNAL_DEADLINE_TEST_WAIT);
    mux.install_journal_failure_notifier_for_test(failed);
    let (entered, entered_receiver) = sync_channel(1);
    let (release, release_receiver) = sync_channel(1);
    mux.install_journal_before_commit_for_test(entered, release_receiver);
    mux.install_journal_failing_statement_after_hold_for_test();
    mux.try_journal_terminal_output(terminal, Arc::from("stall-generation"), 1, b"kept".to_vec())
        .unwrap();
    entered_receiver.recv_timeout(Duration::from_secs(5)).unwrap();
    // Hold the commit until its deadline has passed (the writer may not fail meanwhile).
    let early =
        failed_receiver.recv_timeout(JOURNAL_DEADLINE_TEST_WAIT + Duration::from_millis(500));
    assert!(early.is_err(), "the writer failed while its commit was held: {early:?}");
    release.send(()).unwrap();

    let after =
        mux.append_journal_ingress(&stall_probe_ingress("after"), "client_s", "after_store");
    let stored = failed_receiver.try_recv();
    assert!(stored.is_err(), "one late commit stopped the writer for good: {stored:?}");
    assert!(after.is_ok(), "the append after the late commit failed: {:?}", after.err());
    mux.flush_terminal_journal().unwrap();
    let records = mux.session_journal_after(0, 1024).unwrap().records;
    let output = records.iter().position(|record| {
        record.kind == "terminal.output"
            && record.terminal_output.as_deref() == Some(b"kept".as_slice())
    });
    let append =
        records.iter().position(|record| record.correlation_id.as_deref() == Some("after_store"));
    assert!(output.is_some(), "the held output was kept and committed");
    assert!(append.is_some(), "the append after the late commit is in the journal");
    drop(mux);
    let _ = std::fs::remove_dir_all(root);
}

/// JOURNAL STALL (iii), c-persist's case: the only queued record is a geometry change nobody
/// waits on, and the store rejects it every time, so the writer drops it. Nothing else is queued.
/// A later durable append must still commit: a drop must not leave admission shut.
#[test]
fn a_dropped_last_resize_does_not_shut_admission() {
    let root = stall_test_root("journal-stall-dropped-resize");
    let mux = Mux::open_persistent(
        "journal-stall-dropped-resize",
        crate::SurfaceOptions::default(),
        &root,
    )
    .unwrap();
    let injector = rusqlite::Connection::open(stall_test_database(&root)).unwrap();
    injector
        .execute_batch(
            "CREATE TRIGGER reject_test_terminal_resize
                 BEFORE INSERT ON session_journal
                 WHEN NEW.kind = 'terminal.resized'
                 BEGIN
                   SELECT RAISE(ABORT, 'injected terminal resize failure');
                 END;",
        )
        .unwrap();
    let terminal = Arc::new(public_id("term", 32, TerminalPublicId::parse));
    mux.journal_terminal_resize(terminal, Arc::from("dropped-generation"), 100, 30, 8, 16);
    // The barrier is answered once the resize is dropped (it is queued behind it).
    let flushed = mux.flush_terminal_journal();
    let after =
        mux.append_journal_ingress(&stall_probe_ingress("after-drop"), "client_d", "after_drop");
    assert!(flushed.is_ok(), "the barrier behind a dropped resize failed: {:?}", flushed.err());
    assert!(after.is_ok(), "a dropped resize shut journal admission: {:?}", after.err());
    drop(injector);
    drop(mux);
    let _ = std::fs::remove_dir_all(root);
}
