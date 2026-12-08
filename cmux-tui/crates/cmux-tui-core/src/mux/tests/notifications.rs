//! Durable notifications: sources, per-client acks, clears, reads, and eviction.

use super::*;

#[test]
fn cmux_next_notification_source_is_on_event_marker_and_snapshot_and_survives_restart() {
    let root = std::env::temp_dir()
        .join(format!("cmux-notification-source-{}", WorkspacePublicId::random().unwrap()));
    let session = "notification-source";
    let open = || {
        let registry = WorkspaceRegistry::open(&root, session).unwrap();
        Mux::from_workspace_registry(
            session.into(),
            SurfaceOptions::default(),
            registry,
            ProviderWorkspaceState::default(),
            true,
        )
        .unwrap()
    };
    let mux = open();
    let surface = mux.new_workspace(None, None).unwrap();
    let surface_id = surface.id;
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let events = mux.subscribe();

    mux.post_notification("plain".into(), "".into(), NotificationLevel::Info, Some(surface_id))
        .unwrap();
    mux.post_notification_as(
        &Actor::Daemon,
        "osc".into(),
        "body".into(),
        NotificationLevel::Info,
        Some(surface_id),
        NotificationSource::Terminal,
    )
    .unwrap();
    let sources = events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::Notification(note) => Some((note.title, note.source)),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(
        sources,
        vec![
            ("plain".to_string(), NotificationSource::Cli),
            ("osc".to_string(), NotificationSource::Terminal),
        ]
    );
    assert_eq!(
        mux.terminal_notification(&terminal_id).map(|marker| marker.source),
        Some(NotificationSource::Terminal)
    );
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let sources = snapshot["notifications"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["extra"]["source"].clone())
        .collect::<Vec<_>>();
    assert!(sources.contains(&serde_json::json!("terminal")), "{sources:?}");
    assert!(sources.contains(&serde_json::json!("cli")), "{sources:?}");
    drop(events);
    stop_test_daemon(mux);

    let mux = open();
    let ledger = mux.resource_notifications(16);
    assert_eq!(ledger[0].title, "osc");
    assert_eq!(ledger[0].source, NotificationSource::Terminal);
    assert_eq!(ledger[1].source, NotificationSource::Cli);
    assert_eq!(
        mux.terminal_notification(&terminal_id).map(|marker| marker.source),
        Some(NotificationSource::Terminal)
    );
    stop_test_daemon(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn cmux_next_agent_hook_notifications_have_the_agent_source() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let ingress = crate::agent_hooks::agent_hook_journal_ingress(
        "claude",
        "PermissionRequest",
        Some(&terminal_id.to_string()),
        serde_json::json!({"tool_name":"Bash"}),
    )
    .unwrap();
    mux.apply_agent_hook_record(&ingress, 1).unwrap();
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].source, NotificationSource::Agent);
    assert_eq!(
        mux.terminal_notification(&terminal_id).map(|marker| marker.source),
        Some(NotificationSource::Agent)
    );
}

#[cfg(unix)]
#[test]
fn agent_delivery_posts_a_badge_and_a_banner_and_skips_disabled_completion() {
    let mux = test_mux();
    let dir = cmux_unix_socket::short_test_dir("notify-levels");
    let config = dir.path().join("cmux-next.json");
    std::fs::write(
        &config,
        r#"{"notifications":{"delivery":{
        "permissionRequest":"banner","question":"badge","taskComplete":"off"
    }}}"#,
    )
    .unwrap();
    assert!(mux.start_settings_owner(settings::SettingsPaths {
        config,
        seed: None,
        state_dir: None,
        watch: false,
        reader: Box::new(cmux_config::managed::FixedManagedReader::default()),
    }));
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().unwrap().to_string();
    let events = mux.subscribe();
    for (seq, (event, payload)) in [
        ("PermissionRequest", serde_json::json!({"tool_name":"Bash"})),
        ("PermissionRequest", serde_json::json!({"tool_name":"AskUserQuestion"})),
        ("Stop", serde_json::json!({})),
    ]
    .into_iter()
    .enumerate()
    {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal),
            payload,
        )
        .unwrap();
        mux.apply_agent_hook_record(&ingress, seq as u64 + 1).unwrap();
    }
    let posted: Vec<_> = events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::Notification(note) => Some((note.title, note.desktop)),
            _ => None,
        })
        .collect();
    assert_eq!(
        posted,
        vec![
            ("Claude needs approval".to_owned(), true),
            ("Claude asked a question".to_owned(), false)
        ]
    );
    assert_eq!(mux.resource_notifications(16).len(), 2);
    assert!(mux.surface_notification(surface.id).is_some_and(|marker| marker.unread));
}

/// Leo approved the Keyboard and Notifications settings proposal (2026-12-08): "Go". Task
/// Complete offers Badge like the other events: a finished turn posts its unread record and ring
/// with no desktop banner.
#[cfg(unix)]
#[test]
fn task_complete_badge_posts_the_finish_without_a_banner() {
    let mux = test_mux();
    let dir = cmux_unix_socket::short_test_dir("notify-done-badge");
    let config = dir.path().join("cmux-next.json");
    std::fs::write(&config, r#"{"notifications":{"delivery":{"taskComplete":"badge"}}}"#).unwrap();
    assert!(mux.start_settings_owner(settings::SettingsPaths {
        config,
        seed: None,
        state_dir: None,
        watch: false,
        reader: Box::new(cmux_config::managed::FixedManagedReader::default()),
    }));
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().unwrap().to_string();
    let events = mux.subscribe();
    for (seq, event) in ["UserPromptSubmit", "Stop"].into_iter().enumerate() {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal),
            serde_json::json!({}),
        )
        .unwrap();
        mux.apply_agent_hook_record(&ingress, seq as u64 + 1).unwrap();
    }
    let posted: Vec<bool> = events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::Notification(note) => Some(note.desktop),
            _ => None,
        })
        .collect();
    assert_eq!(posted, vec![false], "a badge-level finish posts once, with no banner");
    assert_eq!(mux.resource_notifications(16).len(), 1);
    assert!(mux.surface_notification(surface.id).is_some_and(|marker| marker.unread));
}

#[test]
fn agent_hook_transitions_post_durable_notifications_once() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let surface_id = surface.id;
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let ingress = |event: &str, native: Value| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal_id.to_string()),
            native,
        )
        .unwrap()
    };
    mux.apply_agent_hook_record(&ingress("SessionStart", serde_json::json!({})), 1).unwrap();
    mux.apply_agent_hook_record(&ingress("UserPromptSubmit", serde_json::json!({})), 2).unwrap();
    assert!(mux.resource_notifications(16).is_empty(), "start and prompt need no attention");

    mux.apply_agent_hook_record(
        &ingress(
            "PermissionRequest",
            serde_json::json!({"tool_name":"Bash","message":"Allow Bash(rm -rf build)?"}),
        ),
        3,
    )
    .unwrap();
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].title, "Claude needs approval");
    assert_eq!(posted[0].body, "Bash", "redacted prompt text must not leak; tool name may");
    assert_eq!(posted[0].level, NotificationLevel::Warning);
    assert_eq!(posted[0].terminal_id.as_ref(), Some(&terminal_id));
    assert!(mux.surface_notification(surface_id).is_some_and(|marker| marker.unread));

    // A replayed sequence (restart repair) is a fence no-op and must not
    // post a second notification.
    mux.apply_agent_hook_record(
        &ingress("PermissionRequest", serde_json::json!({"message":"again"})),
        3,
    )
    .unwrap();
    assert_eq!(mux.resource_notifications(16).len(), 1);

    mux.apply_agent_hook_record(&ingress("Stop", serde_json::json!({})), 4).unwrap();
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), 2);
    assert_eq!(posted[0].title, "Claude finished");
    assert_eq!(posted[0].level, NotificationLevel::Info);

    // The rows are durable resource effects: the public snapshot carries
    // them with an empty per-client read set.
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let rows = snapshot["notifications"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    for row in rows {
        assert_eq!(row["read_by"], serde_json::json!([]));
        assert_eq!(row["terminal_id"], serde_json::json!(terminal_id));
    }
}

#[test]
fn a_turn_that_ends_while_its_subagents_run_finishes_when_the_last_one_ends() {
    // manaflow-ai/cmux#25563: Claude Code's `Stop` comes while background
    // subagents it started still run; the dot waits for the whole task.
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let surface_id = surface.id;
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let apply = |event: &str, native: Value, sequence: u64| {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal_id.to_string()),
            native,
        )
        .unwrap();
        mux.apply_agent_hook_record(&ingress, sequence).unwrap();
    };
    let session = serde_json::json!({"session_id": "native-1"});
    let child = |agent: &str| serde_json::json!({"session_id": "native-1", "agent_id": agent});
    apply("SessionStart", session.clone(), 1);
    apply("UserPromptSubmit", session.clone(), 2);
    apply("SubagentStart", child("agent-a"), 3);
    apply("SubagentStart", child("agent-b"), 4);
    apply("Stop", session.clone(), 5);
    assert!(mux.resource_notifications(16).is_empty(), "its subagents still run");
    assert!(!mux.surface_notification(surface_id).is_some_and(|marker| marker.unread));

    apply("SubagentStop", child("agent-a"), 6);
    assert!(mux.resource_notifications(16).is_empty(), "one subagent still runs");

    apply("SubagentStop", child("agent-b"), 7);
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].title, "Claude finished");
    assert!(mux.surface_notification(surface_id).is_some_and(|marker| marker.unread));

    // A subagent that ends inside its turn (a foreground one) holds nothing.
    apply("UserPromptSubmit", session.clone(), 8);
    apply("SubagentStart", child("agent-c"), 9);
    apply("SubagentStop", child("agent-c"), 10);
    apply("Stop", session.clone(), 11);
    assert_eq!(mux.resource_notifications(16).len(), 2);

    // A start that arrives after its own end counts nothing.
    apply("SubagentStop", child("agent-d"), 12);
    apply("SubagentStart", child("agent-d"), 13);
    apply("UserPromptSubmit", session.clone(), 14);
    apply("Stop", session.clone(), 15);
    assert_eq!(mux.resource_notifications(16).len(), 3);

    // A foreground subagent of an interrupted turn whose end never came
    // does not hold the next turn's finish.
    apply("UserPromptSubmit", session.clone(), 16);
    apply("SubagentStart", child("agent-e"), 17);
    apply("UserPromptSubmit", session.clone(), 18);
    apply("Stop", session.clone(), 19);
    assert_eq!(mux.resource_notifications(16).len(), 4);

    // A session that ends posts the finish it held.
    apply("UserPromptSubmit", session.clone(), 20);
    apply("SubagentStart", child("agent-f"), 21);
    apply("Stop", session.clone(), 22);
    assert_eq!(mux.resource_notifications(16).len(), 4, "agent-f still runs");
    apply("SessionEnd", session, 23);
    assert_eq!(mux.resource_notifications(16).len(), 5);
}

#[test]
fn a_held_agent_finish_retries_after_notification_preparation_fails() {
    for event in ["SubagentStop", "SessionEnd", "SessionStart"] {
        assert_held_agent_finish_retries(event);
    }
}

#[test]
fn stale_child_hooks_cannot_hold_a_new_sessions_finish() {
    for (new_session, replay_sequence) in [("new", 2), ("new", 6), ("old", 6)] {
        let mux = test_mux();
        let surface = mux.new_workspace(None, None).unwrap();
        let terminal = surface.terminal_public_id().cloned().unwrap();
        let ingress = |event: &str, session: &str, observed: u64| {
            let mut ingress = crate::agent_hooks::agent_hook_journal_ingress(
                "claude",
                event,
                Some(&terminal.to_string()),
                serde_json::json!({"session_id": session, "agent_id": "old-child"}),
            )
            .unwrap();
            crate::agent_hooks::stamp_agent_hook_observed_at(&mut ingress, observed);
            ingress
        };
        let old_child = ingress("SubagentStart", "old", 200);
        mux.apply_agent_hook_record(&ingress("SessionStart", "old", 100), 1).unwrap();
        mux.apply_agent_hook_record(&old_child, 2).unwrap();
        mux.apply_agent_hook_record(&ingress("SessionEnd", "old", 300), 3).unwrap();
        mux.apply_agent_hook_record(&ingress("SessionStart", new_session, 400), 4).unwrap();
        mux.apply_agent_hook_record(&ingress("UserPromptSubmit", new_session, 500), 5).unwrap();
        mux.apply_agent_hook_record(&old_child, replay_sequence).unwrap();
        mux.apply_agent_hook_record(&ingress("Stop", new_session, 700), 7).unwrap();
        let posted = mux.resource_notifications(16);
        assert_eq!(posted.len(), 1, "{new_session}, replay sequence {replay_sequence}");
        assert_eq!(posted[0].title, "Claude finished");
    }
}

#[test]
fn a_child_completion_projected_after_its_parents_stop_releases_the_finish() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().cloned().unwrap();
    let apply = |event: &str, sequence| {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal.to_string()),
            serde_json::json!({"session_id": "session", "agent_id": "child"}),
        )
        .unwrap();
        mux.apply_agent_hook_record(&ingress, sequence).unwrap();
    };
    apply("SessionStart", 1);
    apply("UserPromptSubmit", 2);
    apply("SubagentStart", 3);
    apply("Stop", 5);
    assert!(mux.resource_notifications(16).is_empty());
    // Journal commits are ordered, but independent ingress projections can finish out of order.
    apply("SubagentStop", 4);
    assert_eq!(mux.resource_notifications(16).len(), 1);
    apply("SubagentStop", 4);
    assert_eq!(mux.resource_notifications(16).len(), 1, "a retry still posts once");
}

#[test]
fn a_committed_child_start_holds_a_later_stop_before_its_own_projection() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().cloned().unwrap();
    let ingress = |event: &str| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal.to_string()),
            serde_json::json!({"session_id": "session", "agent_id": "child"}),
        )
        .unwrap()
    };
    for event in ["SessionStart", "UserPromptSubmit"] {
        mux.append_journal_ingress(&ingress(event), "test", event).unwrap();
    }
    // The writer committed this ingress, but its caller has not projected it yet (or
    // received an indeterminate result after commit admission). Its retry row is durable.
    let child = ingress("SubagentStart");
    let validated = mux.journal_kernel.validate_ingress(&child).unwrap();
    let child_commit = mux
        .workspace_registry
        .lock()
        .unwrap()
        .append_journal_ingress(&child, &validated, "test", "child-start")
        .unwrap();
    mux.append_journal_ingress(&ingress("Stop"), "test", "parent-stop").unwrap();
    assert!(mux.resource_notifications(16).is_empty(), "the committed child still runs");
    mux.finish_journal_ingress(&child, "test", "child-start", child_commit).unwrap();
    assert!(mux.resource_notifications(16).is_empty(), "late projection changes nothing");
    mux.append_journal_ingress(&ingress("SubagentStop"), "test", "child-stop").unwrap();
    assert_eq!(mux.resource_notifications(16).len(), 1);
    mux.append_journal_ingress(&ingress("SubagentStop"), "test", "child-stop").unwrap();
    assert_eq!(mux.resource_notifications(16).len(), 1, "a retry still posts once");
}

#[test]
fn a_committed_stop_preserves_background_children_for_the_next_turn() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().cloned().unwrap();
    let ingress = |event: &str| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal.to_string()),
            serde_json::json!({"session_id": "session", "agent_id": "child"}),
        )
        .unwrap()
    };
    for event in ["SessionStart", "UserPromptSubmit", "SubagentStart"] {
        mux.append_journal_ingress(&ingress(event), "test", event).unwrap();
    }
    let stop = ingress("Stop");
    let validated = mux.journal_kernel.validate_ingress(&stop).unwrap();
    mux.workspace_registry
        .lock()
        .unwrap()
        .append_journal_ingress(&stop, &validated, "test", "first-stop")
        .unwrap();
    mux.append_journal_ingress(&ingress("UserPromptSubmit"), "test", "second-prompt").unwrap();
    mux.append_journal_ingress(&ingress("Stop"), "test", "second-stop").unwrap();
    assert!(mux.resource_notifications(16).is_empty(), "the background child still runs");
    mux.append_journal_ingress(&ingress("SubagentStop"), "test", "child-stop").unwrap();
    assert_eq!(mux.resource_notifications(16).len(), 1, "only the latest turn finishes");
}

fn assert_held_agent_finish_retries(release_event: &str) {
    let root = std::env::temp_dir()
        .join(format!("cmux-held-finish-retry-{}", WorkspacePublicId::random().unwrap()));
    let mux = open_persistent_test_mux("held-finish-retry", &root);
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let ingress = |event: &str| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal_id.to_string()),
            serde_json::json!({"session_id": "retry-session", "agent_id": "child"}),
        )
        .unwrap()
    };
    for (sequence, event) in
        ["SessionStart", "UserPromptSubmit", "SubagentStart", "Stop"].into_iter().enumerate()
    {
        mux.apply_agent_hook_record(&ingress(event), sequence as u64 + 1).unwrap();
    }
    assert!(mux.resource_notifications(16).is_empty());

    // Fail before posting, as a transient store error can. The durable hook
    // projector retries the same release hook after the store becomes available.
    let database = mux.workspace_registry.lock().unwrap().session_journal_database_path().unwrap();
    let connection = rusqlite::Connection::open(database).unwrap();
    connection
        .execute_batch(
            "CREATE TRIGGER fail_held_notification BEFORE INSERT ON resource_effect_receipts
             WHEN NEW.operation = 'notification.create'
             BEGIN SELECT RAISE(ABORT, 'forced notification preparation failure'); END;",
        )
        .unwrap();
    let release = ingress(release_event);
    let error = mux.apply_agent_hook_record(&release, 5).unwrap_err();
    assert!(format!("{error:#}").contains("forced notification preparation failure"));
    assert!(mux.resource_notifications(16).is_empty());
    connection.execute_batch("DROP TRIGGER fail_held_notification").unwrap();

    mux.apply_agent_hook_record(&release, 5).unwrap();
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), 1, "{release_event} must retry the held finish");
    assert_eq!(posted[0].title, "Claude finished");
    assert!(mux.surface_notification(surface.id).is_some_and(|marker| marker.unread));
    mux.apply_agent_hook_record(&release, 5).unwrap();
    assert_eq!(mux.resource_notifications(16).len(), 1, "a replay must not post twice");
    drop(connection);
    stop_test_daemon(mux);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn notification_ack_is_per_client_and_replay_safe() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let surface_id = surface.id;
    let first = mux
        .post_notification("one".into(), "".into(), NotificationLevel::Info, Some(surface_id))
        .unwrap();
    let second = mux
        .post_notification("two".into(), "".into(), NotificationLevel::Error, Some(surface_id))
        .unwrap();
    assert_ne!(first, second);
    let ledger = mux.resource_notifications(16);
    let (newest, oldest) = (ledger[0].id.clone(), ledger[1].id.clone());
    let revision_before = mux.with_state(|state| state.resource_revision);
    let epoch_before = mux.resource_event_epoch();

    let mutation = WorkspaceMutation::daemon("ack-a-1", "test").unwrap();
    let ack =
        mux.ack_notifications(&mutation, None, "mac-a", std::slice::from_ref(&oldest)).unwrap();
    assert!(!ack.replayed);
    assert_eq!(ack.result["acknowledged"], serde_json::json!([oldest]));
    assert_eq!(ack.result["unknown"], serde_json::json!([]));
    assert_eq!(ack.revision, revision_before + 1);
    assert_eq!(mux.with_state(|state| state.resource_revision), revision_before + 1);
    assert!(mux.resource_event_epoch() > epoch_before, "subscribers must wake");
    assert_eq!(mux.notification_read_by(&oldest), vec!["mac-a".to_string()]);
    assert!(mux.notification_read_by(&newest).is_empty());
    // The shared console marker is not a per-client read.
    assert!(mux.surface_notification(surface_id).is_some_and(|marker| marker.unread));

    // Same key, same input: replay without a new revision or a new row.
    let replay =
        mux.ack_notifications(&mutation, None, "mac-a", std::slice::from_ref(&oldest)).unwrap();
    assert!(replay.replayed);
    assert_eq!(replay.revision, revision_before + 1);
    assert_eq!(mux.with_state(|state| state.resource_revision), revision_before + 1);

    // A second client keeps its own state and sees the merged set.
    let mutation_b = WorkspaceMutation::daemon("ack-b-1", "test").unwrap();
    let unknown = NotificationPublicId::random().unwrap();
    let ack_b = mux
        .ack_notifications(
            &mutation_b,
            None,
            "mac-b",
            &[newest.clone(), oldest.clone(), unknown.clone(), oldest.clone()],
        )
        .unwrap();
    assert_eq!(ack_b.result["acknowledged"], serde_json::json!([newest, oldest]));
    assert_eq!(ack_b.result["unknown"], serde_json::json!([unknown]));
    assert_eq!(mux.notification_read_by(&oldest), vec!["mac-a".to_string(), "mac-b".to_string()]);
    assert_eq!(mux.notification_read_by(&newest), vec!["mac-b".to_string()]);

    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let rows = snapshot["notifications"].as_array().unwrap();
    let row = |id: &NotificationPublicId| {
        rows.iter().find(|row| row["id"] == serde_json::json!(id)).cloned().unwrap()
    };
    assert_eq!(row(&oldest)["read_by"], serde_json::json!(["mac-a", "mac-b"]));
    assert_eq!(row(&newest)["read_by"], serde_json::json!(["mac-b"]));

    // The ack publishes one upsert delta per acknowledged row so remote
    // feeds converge without a snapshot.
    let page = mux.resource_events_after(revision_before).unwrap();
    let ack_batch =
        page.batches.iter().find(|batch| batch.revision == revision_before + 2).unwrap();
    let changes = ack_batch.changes.as_array().unwrap();
    assert_eq!(changes.len(), 2);
    assert!(changes.iter().all(|change| {
        change["resource"] == "notification"
            && change["kind"] == "upsert"
            && change["value"]["read_by"].as_array().unwrap().contains(&serde_json::json!("mac-b"))
    }));

    let bad = WorkspaceMutation::daemon("ack-bad", "test").unwrap();
    assert!(mux.ack_notifications(&bad, None, "has space", &[oldest]).is_err());
}

#[test]
fn notification_clear_removes_rows_everywhere_and_survives_restart() {
    let root = std::env::temp_dir()
        .join(format!("cmux-notification-clear-{}", WorkspacePublicId::random().unwrap()));
    let session = "notification-clear";
    let open = || {
        let registry = WorkspaceRegistry::open(&root, session).unwrap();
        Mux::from_workspace_registry(
            session.into(),
            SurfaceOptions::default(),
            registry,
            ProviderWorkspaceState::default(),
            true,
        )
        .unwrap()
    };
    let mux = open();
    let first = mux.new_workspace(None, None).unwrap();
    let second = mux.new_workspace(None, None).unwrap();
    let first_terminal = first.terminal_public_id().cloned().unwrap();
    mux.create_durable_notification(
        &Actor::Daemon,
        "n-a",
        "a".into(),
        Some("sub".into()),
        "".into(),
        NotificationLevel::Info,
        Some(first.id),
        NotificationSource::Cli,
    )
    .unwrap();
    mux.create_durable_notification(
        &Actor::Daemon,
        "n-b",
        "b".into(),
        None,
        "".into(),
        NotificationLevel::Info,
        Some(second.id),
        NotificationSource::Cli,
    )
    .unwrap();
    mux.create_durable_notification(
        &Actor::Daemon,
        "n-c",
        "c".into(),
        None,
        "".into(),
        NotificationLevel::Info,
        Some(first.id),
        NotificationSource::Cli,
    )
    .unwrap();
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let row_a = snapshot["notifications"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["title"] == "a")
        .cloned()
        .unwrap();
    assert_eq!(row_a["subtitle"], "sub", "subtitle rides the row");
    let mutation = WorkspaceMutation::daemon("ack-a", "test").unwrap();
    let ledger = mux.resource_notifications(8);
    let id_b = ledger.iter().find(|entry| entry.title == "b").unwrap().id.clone();
    mux.ack_notifications(&mutation, None, "mac-a", std::slice::from_ref(&id_b)).unwrap();
    let revision_before = mux.with_state(|state| state.resource_revision);

    // Clear one terminal: its two rows go, the other terminal's row stays.
    let clear = WorkspaceMutation::daemon("clear-first", "test").unwrap();
    let commit = mux.clear_notifications(&clear, None, Some(&first_terminal)).unwrap();
    assert!(!commit.replayed);
    assert_eq!(commit.result["cleared"].as_array().unwrap().len(), 2);
    let remaining = mux.resource_notifications(8);
    assert_eq!(remaining.iter().map(|entry| entry.title.as_str()).collect::<Vec<_>>(), vec!["b"]);
    assert!(mux.surface_notification(first.id).is_none(), "console marker dropped with the rows");
    let page = mux.resource_events_after(revision_before).unwrap();
    let batch = page.batches.iter().find(|batch| batch.revision == revision_before + 1).unwrap();
    assert!(
        batch
            .changes
            .as_array()
            .unwrap()
            .iter()
            .all(|change| change["kind"] == "delete" && change["resource"] == "notification")
    );
    // Replay is a no-op.
    let replay = mux.clear_notifications(&clear, None, Some(&first_terminal)).unwrap();
    assert!(replay.replayed);
    drop(mux);

    let mux = open();
    let titles =
        mux.resource_notifications(8).iter().map(|entry| entry.title.clone()).collect::<Vec<_>>();
    assert_eq!(titles, vec!["b"], "cleared rows must not come back from the receipts");
    assert_eq!(mux.notification_read_by(&id_b), vec!["mac-a".to_string()]);
    // Clear everything.
    let all = WorkspaceMutation::daemon("clear-all", "test").unwrap();
    mux.clear_notifications(&all, None, None).unwrap();
    assert!(mux.resource_notifications(8).is_empty());
    assert!(mux.notification_read_by(&id_b).is_empty());
    drop(mux);
    let mux = open();
    assert!(mux.resource_notifications(8).is_empty());
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn notification_reads_survive_restart_and_eviction_prunes_them() {
    let root = std::env::temp_dir()
        .join(format!("cmux-notification-reads-{}", WorkspacePublicId::random().unwrap()));
    let session = "notification-reads";
    let open = || {
        let registry = WorkspaceRegistry::open(&root, session).unwrap();
        Mux::from_workspace_registry(
            session.into(),
            SurfaceOptions::default(),
            registry,
            ProviderWorkspaceState::default(),
            true,
        )
        .unwrap()
    };
    let mux = open();
    let surface = mux.new_workspace(None, None).unwrap();
    let surface_id = surface.id;
    mux.post_notification("kept".into(), "".into(), NotificationLevel::Info, Some(surface_id))
        .unwrap();
    let kept = mux.resource_notifications(1)[0].id.clone();
    let mutation = WorkspaceMutation::daemon("ack-restart", "test").unwrap();
    mux.ack_notifications(&mutation, None, "mac-a", std::slice::from_ref(&kept)).unwrap();
    drop(mux);

    let mux = open();
    assert_eq!(mux.notification_read_by(&kept), vec!["mac-a".to_string()]);
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let row = snapshot["notifications"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["id"] == serde_json::json!(kept))
        .cloned()
        .unwrap();
    assert_eq!(row["read_by"], serde_json::json!(["mac-a"]));
    // Replay across restart still returns the original commit.
    let replay =
        mux.ack_notifications(&mutation, None, "mac-a", std::slice::from_ref(&kept)).unwrap();
    assert!(replay.replayed);

    // Evict `kept` from the bounded ledger, then acknowledge something
    // else: the stale read row must be gone from memory and from disk.
    let surface_id = mux.resource_surface_for_terminal(
        mux.resource_notifications(1)[0].terminal_id.as_ref().unwrap(),
    );
    for index in 0..256 {
        mux.post_notification(
            format!("fill-{index}"),
            "".into(),
            NotificationLevel::Info,
            surface_id,
        )
        .unwrap();
    }
    assert!(mux.resource_notifications(256).iter().all(|entry| entry.id != kept));
    assert!(mux.notification_read_by(&kept).is_empty());
    // The prune rides the committed create that evicted `kept`, not an
    // acknowledgement, and only once the receipts no longer retain it.
    let newest = mux.resource_notifications(1)[0].id.clone();
    let prune = WorkspaceMutation::daemon("ack-newest", "test").unwrap();
    mux.ack_notifications(&prune, None, "mac-a", std::slice::from_ref(&newest)).unwrap();
    let stale_rows = mux
        .workspace_registry
        .lock()
        .unwrap()
        .durable_notification_read_clients(kept.as_str())
        .unwrap();
    assert!(stale_rows.is_empty(), "evicted notification kept read rows: {stale_rows:?}");
    drop(mux);
    let mux = open();
    assert!(mux.notification_read_by(&kept).is_empty());
    assert_eq!(mux.notification_read_by(&newest), vec!["mac-a".to_string()]);
    let _ = std::fs::remove_dir_all(&root);
}

/// Random creates, acks from several clients, replays, and restarts must
/// keep one invariant: a retained notification's `read_by` is exactly the
/// set of clients that acknowledged it while it was retained.
#[test]
fn notification_read_state_converges_under_random_operations() {
    let root = std::env::temp_dir()
        .join(format!("cmux-notification-fuzz-{}", WorkspacePublicId::random().unwrap()));
    let session = "notification-fuzz";
    let open = || {
        let registry = WorkspaceRegistry::open(&root, session).unwrap();
        Mux::from_workspace_registry(
            session.into(),
            SurfaceOptions::default(),
            registry,
            ProviderWorkspaceState::default(),
            true,
        )
        .unwrap()
    };
    let mut mux = open();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let clients = ["mac-a", "mac-b", "phone-c"];
    let mut expected: HashMap<NotificationPublicId, BTreeSet<String>> = HashMap::new();
    let mut retained: VecDeque<NotificationPublicId> = VecDeque::new();
    let mut seed: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let mut ack_counter = 0u64;
    let mut last_ack: Option<(WorkspaceMutation, String, Vec<NotificationPublicId>)> = None;
    for step in 0..400u64 {
        match next() % 10 {
            0..=3 => {
                let surface_id = mux.resource_surface_for_terminal(&terminal_id);
                mux.post_notification(
                    format!("n-{step}"),
                    "".into(),
                    NotificationLevel::Info,
                    surface_id,
                )
                .unwrap();
                let id = mux.resource_notifications(1)[0].id.clone();
                retained.push_back(id.clone());
                expected.insert(id, BTreeSet::new());
                while retained.len() > 256 {
                    let evicted = retained.pop_front().unwrap();
                    expected.remove(&evicted);
                }
            }
            4..=6 if !retained.is_empty() => {
                let client = clients[(next() % clients.len() as u64) as usize];
                let count = 1 + (next() % 4) as usize;
                let ids = (0..count)
                    .map(|_| retained[(next() % retained.len() as u64) as usize].clone())
                    .collect::<Vec<_>>();
                ack_counter += 1;
                let mutation =
                    WorkspaceMutation::daemon(format!("fuzz-ack-{ack_counter}"), "test").unwrap();
                mux.ack_notifications(&mutation, None, client, &ids).unwrap();
                for id in &ids {
                    expected.get_mut(id).unwrap().insert(client.to_string());
                }
                last_ack = Some((mutation, client.to_string(), ids));
            }
            7 => {
                if let Some((mutation, client, ids)) = &last_ack {
                    let replay = mux.ack_notifications(mutation, None, client, ids).unwrap();
                    assert!(replay.replayed, "step {step}: replay must not re-commit");
                }
            }
            8 => {
                drop(mux);
                mux = open();
            }
            _ => {}
        }
        for id in &retained {
            let actual = mux.notification_read_by(id).into_iter().collect::<BTreeSet<_>>();
            assert_eq!(&actual, &expected[id], "step {step}: read set diverged for {id}");
        }
    }
    drop(mux);
    let mux = open();
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    for row in snapshot["notifications"].as_array().unwrap() {
        let id = NotificationPublicId::parse(row["id"].as_str().unwrap()).unwrap();
        let read_by = row["read_by"]
            .as_array()
            .unwrap()
            .iter()
            .map(|value| value.as_str().unwrap().to_string())
            .collect::<BTreeSet<_>>();
        assert_eq!(read_by, expected[&id], "restart lost or invented a read mark for {id}");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// `cmux notify --workspace ws_…` (and `--clear --workspace`): a notification
/// scoped to a workspace names it (the row's `extra.workspace_id` and the
/// app's `notification` event), and a workspace clear removes that
/// workspace's rows and its terminals' rows, never another workspace's.
#[test]
fn notification_workspace_scope_names_the_workspace_and_clears_only_it() {
    let root = std::env::temp_dir()
        .join(format!("cmux-notification-workspace-{}", WorkspacePublicId::random().unwrap()));
    let session = "notification-workspace";
    let mux = open_persistent_test_mux(session, &root);
    let first = mux.new_workspace(None, None).unwrap();
    let second = mux.new_workspace(None, None).unwrap();
    let workspace_of = |surface: SurfaceId| {
        mux.with_state(|state| {
            let id = Mux::workspace_for_surface_in_state(state, surface).unwrap();
            state.workspaces.iter().find(|workspace| workspace.id == id).unwrap().public_id.clone()
        })
    };
    let first_workspace = workspace_of(first.id);
    let first_terminal = first.terminal_public_id().cloned().unwrap();
    let second_terminal = second.terminal_public_id().cloned().unwrap();
    let events = mux.subscribe();
    let create = |key: &str, title: &str, scope: Value| {
        let mut params = serde_json::json!({
            "machine":"current", "session":"current", "title":title, "body":"",
        });
        params.as_object_mut().unwrap().extend(scope.as_object().unwrap().clone());
        public_request(&mux, key, "notification.create", params, Some(key))
    };

    let scoped = create("n-ws", "ws", serde_json::json!({"workspace_id": first_workspace}));
    let row = &scoped["result"]["value"];
    assert_eq!(row["extra"]["workspace_id"], first_workspace.as_str(), "{scoped}");
    assert!(row.get("terminal_id").is_none(), "{scoped}");
    let event = events
        .try_iter()
        .find_map(|event| match event {
            MuxEvent::Notification(note) if note.title == "ws" => Some(note),
            _ => None,
        })
        .expect("the workspace notification is announced");
    assert!(format!("{event:?}").contains(first_workspace.as_str()), "{event:?}");

    create("n-first", "first", serde_json::json!({"terminal_id": first_terminal}));
    create("n-second", "second", serde_json::json!({"terminal_id": second_terminal}));
    let missing = create(
        "n-missing",
        "missing",
        serde_json::json!({"workspace_id": WorkspacePublicId::random().unwrap()}),
    );
    assert!(missing.get("error").is_some(), "an unknown workspace is refused: {missing}");
    let both = create(
        "n-both",
        "both",
        serde_json::json!({"workspace_id": first_workspace, "terminal_id": first_terminal}),
    );
    assert!(
        both.get("error").is_some(),
        "terminal_id and workspace_id are one or the other: {both}"
    );

    let cleared = public_request(
        &mux,
        "clear-ws",
        "notification.clear",
        serde_json::json!({"machine":"current","session":"current","workspace_id":first_workspace}),
        Some("clear-ws"),
    );
    assert_eq!(
        cleared["result"]["value"]["cleared"].as_array().map(Vec::len),
        Some(2),
        "{cleared}"
    );
    let titles =
        mux.resource_notifications(8).iter().map(|entry| entry.title.clone()).collect::<Vec<_>>();
    assert_eq!(titles, vec!["second"], "another workspace's row stays");

    // One row by its id (the notifications panel's Clear on a row an agent chat posted,
    // which has no terminal): only that row goes.
    create("n-loose", "loose", serde_json::json!({}));
    let loose =
        mux.resource_notifications(8).into_iter().find(|entry| entry.title == "loose").unwrap();
    assert!(loose.terminal_id.is_none());
    let mixed = public_request(
        &mux,
        "clear-mixed",
        "notification.clear",
        serde_json::json!({"machine":"current","session":"current",
            "notification_id":loose.id, "terminal_id":second_terminal}),
        Some("clear-mixed"),
    );
    assert!(mixed.get("error").is_some(), "one scope at a time: {mixed}");
    let one = public_request(
        &mux,
        "clear-one",
        "notification.clear",
        serde_json::json!({"machine":"current","session":"current","notification_id":loose.id}),
        Some("clear-one"),
    );
    assert_eq!(one["result"]["value"]["cleared"], serde_json::json!([loose.id]), "{one}");
    let titles =
        mux.resource_notifications(8).iter().map(|entry| entry.title.clone()).collect::<Vec<_>>();
    assert_eq!(titles, vec!["second"], "the other rows stay");

    // The last unread row of a terminal goes with its ring: nothing is left
    // that still marks the tab unread.
    assert!(mux.surface_notification(second.id).is_some_and(|marker| marker.unread));
    let row = mux.resource_notifications(8).remove(0);
    let last = public_request(
        &mux,
        "clear-last",
        "notification.clear",
        serde_json::json!({"machine":"current","session":"current","notification_id":row.id}),
        Some("clear-last"),
    );
    assert_eq!(last["result"]["value"]["cleared"], serde_json::json!([row.id]), "{last}");
    assert!(mux.resource_notifications(8).is_empty());
    assert!(mux.surface_notification(second.id).is_none(), "its marker goes with the last row");
    drop(events);
    drop(mux);
    let mux = open_persistent_test_mux(session, &root);
    let restored = crate::resource_api::public_session_snapshot(&mux).unwrap();
    assert_eq!(restored["notifications"].as_array().map(Vec::len), Some(0), "{restored}");
    let _ = std::fs::remove_dir_all(&root);
}

/// A ledger row names its `notification` event number and the program that
/// held the terminal when it was posted (memory only), so a typed reply from
/// cmux on iPhone reaches only that program (cmux-next-ios `mailbox_apply.rs`).
#[test]
fn a_posted_notification_remembers_its_event_number_and_poster() {
    // The terminal runs `cat` on a file, then on its input: its foreground group is `cat` from
    // its exec on, and its first output says the exec happened. A shell (the default) may still
    // start up while the test posts, so the poster and a later read named two programs (a full
    // --lib round: left 91199, right 91155; or no poster yet).
    let dir = std::env::temp_dir()
        .join(format!("cmux-notification-poster-{}", WorkspacePublicId::random().unwrap()));
    std::fs::create_dir_all(&dir).unwrap();
    let ready = dir.join("ready");
    std::fs::write(&ready, "ready\n").unwrap();
    let options = SurfaceOptions {
        command: Some(vec!["/bin/cat".into(), ready.display().to_string(), "-".into()]),
        ..SurfaceOptions::default()
    };
    let mux = Mux::new("notification-poster", options);
    let events = mux.subscribe();
    let surface = mux.new_workspace(None, None).unwrap();
    loop {
        match events.recv_timeout(Duration::from_secs(30)).expect("cat printed its file") {
            MuxEvent::SurfaceOutput(id) if id == surface.id => break,
            _ => {}
        }
    }
    mux.post_notification_as(
        &Actor::Daemon,
        "osc".into(),
        "body".into(),
        NotificationLevel::Info,
        Some(surface.id),
        NotificationSource::Terminal,
    )
    .unwrap();
    let number = events
        .try_iter()
        .find_map(|event| match event {
            MuxEvent::Notification(note) => Some(note.notification),
            _ => None,
        })
        .unwrap();
    let row = mux.resource_notifications(1).remove(0);
    let post = mux.notification_post(&row.id).unwrap();
    assert_eq!(post.notification, number);
    // The poster is the terminal's foreground program when the platform can tell.
    if let Some(pid) = surface.process_id()
        && let Some(leader) = crate::platform::foreground_leader(pid)
    {
        let poster = post.poster.expect("a poster");
        assert_eq!(poster.pid, leader);
        assert_eq!(Some(poster.executable), crate::platform::foreground_process_name(pid));
    }
    // A notification with no terminal has no poster.
    mux.post_notification("plain".into(), "".into(), NotificationLevel::Info, None).unwrap();
    let plain = mux.resource_notifications(1).remove(0);
    assert_eq!(mux.notification_post(&plain.id).unwrap().poster, None);
    mux.shutdown();
    let _ = std::fs::remove_dir_all(&dir);
}

/// W1-B: a terminal bell's mark is a `Notification` event with `desktop: false`
/// and the terminal source, so every client (local, and remote through the
/// subscribe `notification` event that carries `desktop`) can pass it on to its
/// host as a bell without a banner, and a second bell on the unread mark posts
/// nothing.
#[test]
fn attention_a_bell_posts_one_notification_event_without_a_desktop_banner() {
    let mux = Mux::new("attention-bell-event", SurfaceOptions::default());
    let surface = mux.new_workspace(None, None).unwrap();
    let events = mux.subscribe();

    mux.post_bell_notification(surface.id);
    mux.post_bell_notification(surface.id);

    let bells = events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::Notification(note) if note.title == "Bell" => Some(note),
            _ => None,
        })
        .collect::<Vec<_>>();
    assert_eq!(bells.len(), 1, "the unread mark absorbs the second bell");
    let bell = &bells[0];
    assert!(!bell.desktop);
    assert_eq!(bell.surface, Some(surface.id));
    assert_eq!(bell.source, NotificationSource::Terminal);
}

/// A cleared notification leaves nothing behind in memory: its post record (event number and
/// poster) goes with its ledger row. Before, `notification_posts` dropped a post only when its
/// row was evicted from the 256-row ledger, which a cleared row never is: every post that was
/// cleared stayed for the daemon's life (agents post at each turn end; the panel clears them).
#[test]
fn clearing_notifications_frees_their_post_records() {
    let mux = test_mux();
    let terminal = mux.new_workspace(None, None).unwrap();
    for round in 0..300 {
        mux.create_durable_notification(
            &Actor::Daemon,
            &format!("post-{round}"),
            "turn ended".into(),
            None,
            "".into(),
            NotificationLevel::Info,
            Some(terminal.id),
            NotificationSource::Cli,
        )
        .unwrap();
        let clear = WorkspaceMutation::daemon(format!("clear-{round}"), "test").unwrap();
        mux.clear_notifications(&clear, None, None).unwrap();
    }
    assert!(mux.resource_notifications(8).is_empty());
    let posts = mux.notification_posts.lock().unwrap().len();
    assert_eq!(posts, 0, "cleared notifications keep {posts} post records");
}

/// The foreground group changes between two lookups (a shell starting a program): the poster must
/// name the leader it reports, never pair one program's PID with another's executable.
#[test]
fn a_poster_names_the_leader_it_reports() {
    let lookups = std::cell::Cell::new(0_u32);
    let group = |_pid: u32| {
        lookups.set(lookups.get() + 1);
        Some(if lookups.get() == 1 { 100 } else { 200 })
    };
    let poster =
        NotificationPoster::of_terminal(7, group, |leader| Some(format!("/bin/program-{leader}")))
            .expect("a poster");
    assert_eq!(poster.executable, format!("/bin/program-{}", poster.pid));
}

/// A mux whose settings file sets `notifications.delivery.blocked` to
/// `level` (`None`: the key is absent, its default).
#[cfg(unix)]
fn blocked_delivery_mux(level: Option<&str>) -> (Arc<Mux>, cmux_unix_socket::TestDir) {
    let mux = test_mux();
    let dir = cmux_unix_socket::short_test_dir("notify-blocked");
    let config = dir.path().join("cmux-next.json");
    let delivery =
        level.map_or(serde_json::json!({}), |level| serde_json::json!({"blocked": level}));
    std::fs::write(
        &config,
        serde_json::json!({"notifications": {"delivery": delivery}}).to_string(),
    )
    .unwrap();
    assert!(mux.start_settings_owner(settings::SettingsPaths {
        config,
        seed: None,
        state_dir: None,
        watch: false,
        reader: Box::new(cmux_config::managed::FixedManagedReader::default()),
    }));
    (mux, dir)
}

/// The notifications `report` posts while it runs: title and banner flag.
#[cfg(unix)]
fn posted_during(mux: &Mux, report: impl FnOnce()) -> Vec<(String, bool)> {
    let events = mux.subscribe();
    report();
    events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::Notification(note) => Some((note.title, note.desktop)),
            _ => None,
        })
        .collect()
}

#[cfg(unix)]
#[test]
fn agent_turning_blocked_posts_once_per_transition_when_blocked_delivery_is_banner() {
    let (mux, _dir) = blocked_delivery_mux(Some("banner"));
    let surface = mux.new_workspace(None, None).unwrap();
    let report = |state| {
        mux.report_agent(surface.id, state, AgentSource::Plugin, Some("codex".into())).unwrap();
    };
    assert!(posted_during(&mux, || report(AgentState::Working)).is_empty());
    assert_eq!(
        posted_during(&mux, || report(AgentState::Blocked)),
        vec![("Agent is blocked".to_owned(), true)]
    );
    assert!(mux.surface_notification(surface.id).is_some_and(|marker| marker.unread));
    // Still Blocked: no second post.
    assert!(posted_during(&mux, || report(AgentState::Blocked)).is_empty());
    // Unblocked, then Blocked again: a new transition posts again.
    report(AgentState::Working);
    std::thread::sleep(Duration::from_millis(5));
    assert_eq!(posted_during(&mux, || report(AgentState::Blocked)).len(), 1);
    let blocked = mux
        .resource_notifications(16)
        .into_iter()
        .filter(|note| note.title == "Agent is blocked")
        .collect::<Vec<_>>();
    assert_eq!(blocked.len(), 2);
    assert!(
        blocked.iter().all(|note| note.source == NotificationSource::Agent
            && note.level == NotificationLevel::Warning)
    );
}

#[cfg(unix)]
#[test]
fn agent_blocked_delivery_off_or_unset_suppresses_and_badge_skips_the_banner() {
    for level in [None, Some("off")] {
        let (mux, _dir) = blocked_delivery_mux(level);
        let surface = mux.new_workspace(None, None).unwrap();
        let posted = posted_during(&mux, || {
            mux.report_agent(surface.id, AgentState::Blocked, AgentSource::Plugin, None).unwrap();
        });
        assert!(posted.is_empty(), "{level:?} posted {posted:?}");
        assert!(mux.resource_notifications(16).is_empty(), "{level:?}");
    }
    let (mux, _dir) = blocked_delivery_mux(Some("badge"));
    let surface = mux.new_workspace(None, None).unwrap();
    let posted = posted_during(&mux, || {
        mux.report_agent(surface.id, AgentState::Blocked, AgentSource::Socket, None).unwrap();
    });
    assert_eq!(posted, vec![("Agent is blocked".to_owned(), false)]);
    assert!(mux.surface_notification(surface.id).is_some_and(|marker| marker.unread));
}

#[cfg(unix)]
#[test]
fn agent_hook_block_keeps_its_own_alert_and_posts_no_second_blocked_notification() {
    let (mux, _dir) = blocked_delivery_mux(Some("banner"));
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal = surface.terminal_public_id().unwrap().to_string();
    let ingress = crate::agent_hooks::agent_hook_journal_ingress(
        "claude",
        "PermissionRequest",
        Some(&terminal),
        serde_json::json!({"tool_name":"Bash"}),
    )
    .unwrap();
    let posted = posted_during(&mux, || mux.apply_agent_hook_record(&ingress, 1).unwrap());
    assert_eq!(posted, vec![("Claude needs approval".to_owned(), true)]);
}

#[test]
fn antigravity_stop_waits_for_fully_idle_before_notifying_finished() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let ingress = |event: &str, native: Value| {
        crate::agent_hooks::agent_hook_journal_ingress(
            "antigravity",
            event,
            Some(&terminal_id.to_string()),
            native,
        )
        .unwrap()
    };

    let start = ingress(
        "PreInvocation",
        serde_json::json!({"conversationId": "conv-agy-1", "invocationNum": 1}),
    );
    assert_eq!(start.kind, "agent.turn.started");
    assert_eq!(start.payload["normalized"]["agent_session_id"], serde_json::json!("conv-agy-1"));
    mux.apply_agent_hook_record(&start, 1).unwrap();
    assert_eq!(
        mux.agent_records.lock().unwrap().get(&terminal_id).map(|record| record.state),
        Some(AgentState::Working)
    );

    // Intermediate Stop while background tasks or subagents are still running.
    let busy_payload = serde_json::json!({
        "conversationId": "conv-agy-1",
        "terminationReason": "NO_TOOL_CALL",
        "fullyIdle": false,
        "message": "Waiting on subagents"
    });
    assert_eq!(
        crate::agent_hooks::agent_hook_live_reply("antigravity", "Stop", &busy_payload),
        None
    );
    let busy_stop = ingress("Stop", busy_payload);
    assert_eq!(busy_stop.kind, "agent.state.changed");
    mux.apply_agent_hook_record(&busy_stop, 2).unwrap();
    assert!(
        mux.resource_notifications(16).is_empty(),
        "Stop with fullyIdle=false must not notify finished"
    );
    assert_eq!(
        mux.agent_records.lock().unwrap().get(&terminal_id).map(|record| record.state),
        Some(AgentState::Working)
    );

    // Final Stop once all background work is done.
    let idle_payload = serde_json::json!({
        "conversationId": "conv-agy-1",
        "terminationReason": "NO_TOOL_CALL",
        "fullyIdle": true,
        "message": "All done"
    });
    assert_eq!(
        crate::agent_hooks::agent_hook_live_reply("antigravity", "Stop", &idle_payload).as_deref(),
        Some("All done")
    );
    let idle_stop = ingress("Stop", idle_payload);
    assert_eq!(idle_stop.kind, "agent.turn.completed");
    mux.apply_agent_hook_record(&idle_stop, 3).unwrap();
    let posted = mux.resource_notifications(16);
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].title, "Antigravity finished");
    assert_eq!(
        mux.agent_records.lock().unwrap().get(&terminal_id).map(|record| record.state),
        Some(AgentState::Idle)
    );
}

#[test]
fn antigravity_stop_without_fully_idle_still_completes() {
    let ingress = crate::agent_hooks::agent_hook_journal_ingress(
        "antigravity",
        "Stop",
        None,
        serde_json::json!({"conversationId": "conv-agy-legacy"}),
    )
    .unwrap();
    assert_eq!(ingress.kind, "agent.turn.completed");
    assert_eq!(
        ingress.payload["normalized"]["agent_session_id"],
        serde_json::json!("conv-agy-legacy")
    );
}

/// A notification's ring is one tab's marker: the daemon says so with that tab's
/// `tab-changed`, and never with `tree-changed`, which makes a delta client read the
/// whole tree again (a reply that grows with the session). The same for the read that
/// clears the ring. Counted over a session of 3 workspaces and one of 40: the events of
/// one notification do not grow with the session.
#[test]
fn a_notification_ring_is_one_tab_delta_and_never_a_tree_change() {
    let ring_events = |workspaces: usize| {
        let mux = unique_test_mux("notification-ring");
        let surface = mux.new_workspace(None, None).unwrap().id;
        for _ in 1..workspaces {
            mux.new_workspace(None, None).unwrap();
        }
        let events = mux.subscribe();
        mux.post_notification("done".into(), "".into(), NotificationLevel::Info, Some(surface))
            .unwrap();
        let raised: Vec<MuxEvent> = events.try_iter().collect();
        let tree_changes =
            raised.iter().filter(|event| matches!(event, MuxEvent::TreeChanged)).count();
        let tab_deltas: Vec<&TreeDelta> = raised
            .iter()
            .filter_map(|event| match event {
                MuxEvent::TreeDelta(delta) => Some(delta),
                _ => None,
            })
            .collect();
        assert_eq!(tree_changes, 0, "a notification sent tree-changed: {raised:?}");
        assert_eq!(tab_deltas.len(), 1, "one tab shows the ring: {raised:?}");
        assert_eq!(tab_deltas[0].kind, TreeDeltaKind::TabChanged);
        assert_eq!(tab_deltas[0].surface, Some(surface));
        assert!(
            !tab_deltas[0].entity["notification"].is_null(),
            "the delta carries the ring: {}",
            tab_deltas[0].entity
        );
        stop_test_daemon(mux);
        raised.len()
    };
    assert_eq!(ring_events(3), ring_events(40), "a notification's events grew with the session");
}

/// The frequent actions of a session with working agents name what they changed and never
/// send `tree-changed`, which makes a delta client read the whole tree again (a reply that
/// grows with the session). 100 rounds of: a notification, the ack that clears its ring, a
/// notification and the scoped clear of its terminal, a tab rename, a workspace rename, a tab
/// move inside its pane and a workspace move. Counted in a session of 3 workspaces and of 40
/// here, and of 1,500 in the slow test below: 0 whole-tree events, and as many events in all.
#[test]
fn a_hundred_notifications_renames_and_moves_send_no_tree_change_in_any_session_size() {
    assert_eq!(
        frequent_actions_events(3),
        frequent_actions_events(40),
        "the events of the same actions grew with the session"
    );
}

/// The same count in a session of 1,500 workspaces against one of 40. Making 1,500 workspaces
/// takes about 4 minutes of a debug build, so it is not in the default run:
/// `cargo test -p cmux-tui-core --lib frequent_actions_at_1500 -- --ignored`.
#[test]
#[ignore = "slow: makes 1,500 workspaces (about 4 min); run by name with --ignored"]
fn frequent_actions_at_1500_workspaces_send_no_tree_change_and_as_many_events_as_at_40() {
    assert_eq!(
        frequent_actions_events(40),
        frequent_actions_events(1_500),
        "the events of the same actions grew with the session"
    );
}

/// Runs the 100 rounds in a session of `workspaces` workspaces, fails on any `tree-changed`,
/// and returns how many events the rounds sent in all.
fn frequent_actions_events(workspaces: usize) -> usize {
    let run = |workspaces: usize| {
        let mux = unique_test_mux("no-tree-change");
        let first = mux.new_workspace(None, None).unwrap();
        let (surface, terminal) = (first.id, first.terminal_public_id().cloned().unwrap());
        let second = mux.new_tab(None, None, None).unwrap().id;
        for _ in 1..workspaces {
            mux.new_workspace(None, None).unwrap();
        }
        let (workspace, pane) = mux.with_state(|state| {
            let pane = state.pane_of(surface).unwrap();
            let (wi, _) = state.screen_of(pane).unwrap();
            (state.workspaces[wi].id, pane)
        });
        let events = mux.subscribe();
        let (mut tree_changes, mut all) = (Vec::new(), 0usize);
        // Drained after each action: the mailbox merges a `tree-changed` next to an unread one.
        // Returns the keyed deltas the action sent, so a move can show it moved something.
        let mut count = |action: &str, events: &MuxEventReceiver| {
            let mut deltas = Vec::new();
            for event in events.try_iter() {
                all += 1;
                match event {
                    MuxEvent::TreeChanged => tree_changes.push(action.to_string()),
                    MuxEvent::TreeDelta(delta) => deltas.push((delta.kind, delta.surface)),
                    _ => {}
                }
            }
            deltas
        };
        for round in 0..100 {
            mux.post_notification("done".into(), "".into(), NotificationLevel::Info, Some(surface))
                .unwrap();
            count("notification", &events);
            mux.acknowledge_tab_notifications(surface).unwrap();
            count("ack", &events);
            mux.post_notification(
                "again".into(),
                "".into(),
                NotificationLevel::Info,
                Some(surface),
            )
            .unwrap();
            count("notification", &events);
            mux.clear_notifications(
                &WorkspaceMutation::daemon_local(&format!("clear-{round}")),
                None,
                Some(&terminal),
            )
            .unwrap();
            count("notification.clear", &events);
            assert!(mux.rename_surface(surface, format!("tab {round}")));
            count("rename tab", &events);
            assert!(mux.rename_workspace(workspace, format!("workspace {round}")));
            count("rename workspace", &events);
            // Real moves. An index names the place before which the item goes, so from the first
            // place the target is 2 (the second place) and back it is 0: a target of 1 from the
            // first place moves nothing, and a move that moves nothing proves nothing.
            let to = if round % 2 == 0 { 0 } else { 2 };
            assert!(mux.move_tab(second, pane, to), "round {round}: the tab did not move");
            let moved = count("move tab", &events);
            // In a pane of two tabs a swap is one relocation read from either side: the delta
            // names whichever of the two tabs the commit found to have moved.
            assert!(
                moved.iter().any(|(kind, tab)| {
                    *kind == TreeDeltaKind::TabChanged
                        && [Some(surface), Some(second)].contains(tab)
                }),
                "round {round}: a tab move sent no tab-changed for a tab of the pane: {moved:?}"
            );
            let to = if round % 2 == 0 { 2 } else { 0 };
            assert!(mux.move_workspace(workspace, to), "round {round}: the workspace did not move");
            let moved = count("move workspace", &events);
            assert!(
                moved.iter().any(|(kind, _)| *kind == TreeDeltaKind::WorkspaceMoved),
                "round {round}: a workspace move sent no workspace-moved: {moved:?}"
            );
        }
        tree_changes.sort();
        tree_changes.dedup();
        assert!(
            tree_changes.is_empty(),
            "with {workspaces} workspaces these actions sent tree-changed: {tree_changes:?}"
        );
        stop_test_daemon(mux);
        all
    };
    run(workspaces)
}

/// A selection change (a pane's active tab, a screen's active pane, the focused workspace)
/// sends its workspace's `selection-changed` and never `tree-changed`, which makes a delta
/// client read the whole tree again. 50 rounds of tab select, pane focus, focus by direction
/// and workspace select, in a session of 3 workspaces and of 40: 0 whole-tree events, a
/// selection delta from every action, and as many events in both sizes.
#[test]
fn selection_changes_send_their_workspaces_delta_and_no_tree_change() {
    let run = |workspaces: usize| {
        let mux = unique_test_mux("selection-deltas");
        let first = mux.new_workspace(None, None).unwrap();
        let left = mux.with_state(|state| state.pane_of(first.id).unwrap());
        mux.new_tab(Some(left), None, None).unwrap();
        let right_tab = mux.split(left, SplitDir::Right, None).unwrap();
        let right = mux.with_state(|state| state.pane_of(right_tab.id).unwrap());
        for _ in 1..workspaces {
            mux.new_workspace(None, None).unwrap();
        }
        let workspace = mux.with_state(|state| {
            let (wi, _) = state.screen_of(left).unwrap();
            state.workspaces[wi].id
        });
        let index = mux.with_state(|state| state.workspace_index(workspace).unwrap());
        let other = if index == 0 { 1 } else { 0 };
        let events = mux.subscribe();
        let (mut tree_changes, mut all) = (Vec::new(), 0usize);
        // Drained after each action; returns the workspaces whose selection delta it sent.
        let mut count = |action: &str, events: &MuxEventReceiver| {
            let mut selected = Vec::new();
            for event in events.try_iter() {
                all += 1;
                match event {
                    MuxEvent::TreeChanged => tree_changes.push(action.to_string()),
                    MuxEvent::TreeSelectionChanged(workspace) => selected.push(workspace),
                    _ => {}
                }
            }
            selected
        };
        for round in 0..50 {
            mux.select_tab(Some(left), Some(round % 2), None);
            let sent = count("select tab", &events);
            assert!(sent.contains(&Some(workspace)), "round {round}: select tab sent {sent:?}");
            let target = if round % 2 == 0 { right } else { left };
            assert!(mux.focus_pane(target), "round {round}: the pane did not take the focus");
            let sent = count("focus pane", &events);
            assert!(sent.contains(&Some(workspace)), "round {round}: focus pane sent {sent:?}");
            let direction = if round % 2 == 0 { Direction::Left } else { Direction::Right };
            mux.focus_direction(Some(target), direction).unwrap();
            let sent = count("focus direction", &events);
            assert!(
                sent.contains(&Some(workspace)),
                "round {round}: focus direction sent {sent:?}"
            );
            mux.select_workspace(Some(other), None);
            let sent = count("select workspace", &events);
            assert!(!sent.is_empty(), "round {round}: select workspace sent no selection delta");
            mux.select_workspace(Some(index), None);
            let sent = count("select workspace back", &events);
            assert!(sent.contains(&Some(workspace)), "round {round}: select back sent {sent:?}");
        }
        tree_changes.sort();
        tree_changes.dedup();
        assert!(
            tree_changes.is_empty(),
            "with {workspaces} workspaces these selection changes sent tree-changed: {tree_changes:?}"
        );
        stop_test_daemon(mux);
        all
    };
    assert_eq!(run(3), run(40), "the events of the same selection changes grew with the session");
}
