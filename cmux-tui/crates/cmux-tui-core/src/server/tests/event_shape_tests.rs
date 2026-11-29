use super::*;

#[test]
fn screen_device_changed_event_preserves_identity_and_removal() {
    assert_eq!(
        subscribed_event_json(&MuxEvent::ScreenDeviceChanged(Some(
            "550e8400-e29b-41d4-a716-446655440000".into(),
        ))),
        json!({
            "event": "screen-device-changed",
            "screen_device_id": "550e8400-e29b-41d4-a716-446655440000",
        })
    );
    assert_eq!(
        subscribed_event_json(&MuxEvent::ScreenDeviceChanged(None)),
        json!({
            "event": "screen-device-changed",
            "screen_device_id": null,
        })
    );
}

#[test]
fn agent_presence_changed_event_carries_the_target_and_clears_with_nulls() {
    let presence = crate::AgentPresence {
        activity: crate::AgentActivity::Reading,
        agent: Some(Arc::from("claude")),
        session: Some(Arc::from("s-1")),
        tool: Some(Arc::from("Read")),
        path: Some(Arc::from("/repo/src/lib.rs")),
        line: Some(120),
        updated_at_ms: 41,
    };
    assert_eq!(
        subscribed_event_json(&MuxEvent::AgentPresenceChanged {
            surface: 7,
            presence: Some(Arc::new(presence)),
        }),
        json!({
            "event": "agent-presence-changed",
            "surface": 7,
            "activity": "reading",
            "agent": "claude",
            "session": "s-1",
            "tool": "Read",
            "path": "/repo/src/lib.rs",
            "line": 120,
            "updated_at_ms": 41,
        })
    );
    assert_eq!(
        subscribed_event_json(&MuxEvent::AgentPresenceChanged { surface: 7, presence: None }),
        json!({
            "event": "agent-presence-changed",
            "surface": 7,
            "activity": null,
            "agent": null,
            "session": null,
            "tool": null,
            "path": null,
            "line": null,
            "updated_at_ms": null,
        })
    );
}

#[test]
fn graphics_status_events_preserve_structured_localization_data() {
    assert_eq!(
        subscribed_event_json(&MuxEvent::GraphicsStatus(
            GraphicsStatus::KittyImageBudgetUpdateFailed {
                retry_exhausted: true,
                summary: Arc::<str>::from("surface 7: offline"),
            },
        )),
        json!({
            "event": "graphics-status",
            "kind": "kitty-image-budget-update-failed",
            "retry_exhausted": true,
            "summary": "surface 7: offline",
        })
    );
    assert_eq!(
        subscribed_event_json(&MuxEvent::GraphicsStatus(
            GraphicsStatus::CellPixelUpdateRetriesExhausted {
                attempts: 5,
                remaining: 2,
                cell_pixels: (8, 16),
            },
        )),
        json!({
            "event": "graphics-status",
            "kind": "cell-pixel-update-retries-exhausted",
            "attempts": 5,
            "remaining": 2,
            "cell_width": 8,
            "cell_height": 16,
        })
    );
}

#[test]
fn scroll_surface_emits_one_scroll_changed_event() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((20, 4))).unwrap();
    surface
        .try_with_terminal(|term| {
            for i in 0..20 {
                term.vt_write(format!("line{i}\r\n").as_bytes());
            }
        })
        .unwrap();
    let shared_scrollbar = surface.try_with_terminal(|term| term.scrollbar().unwrap()).unwrap();
    let view_scrollbar = surface.view_scrollbar().unwrap();
    let events = mux.subscribe();

    handle_command(
        &mux,
        mux.local_test_client(0),
        Command::ScrollSurface { surface: surface.id, delta: -5 },
        &test_writer(),
    )
    .unwrap();

    let event = events.recv_timeout(Duration::from_secs(1)).unwrap();
    assert!(matches!(
        event,
        MuxEvent::ScrollChanged { surface: id, offset, at_bottom: false }
            if id == surface.id && offset > 0
    ));
    assert!(matches!(events.try_recv(), Err(TryRecvError::Empty)));
    let scrolled = surface.try_with_terminal(|term| term.scrollbar().unwrap()).unwrap();
    assert!(
        scrolled.scrolled_back() && scrolled.offset + 5 == shared_scrollbar.offset,
        "scroll-surface moves the terminal viewport that render attaches show"
    );
    assert_eq!(
        surface.view_scrollbar().unwrap().offset + 5,
        view_scrollbar.offset,
        "scroll-surface also moves the placement's in-process frontend view"
    );

    handle_command(
        &mux,
        mux.local_test_client(0),
        Command::ScrollSurface { surface: surface.id, delta: 0 },
        &test_writer(),
    )
    .unwrap();
    assert!(matches!(events.try_recv(), Err(TryRecvError::Empty)));
}

/// A hook-reported agent keeps `session` for its human label (the hook
/// marker is dropped), so `list-agents` and `agent-changed` carry the
/// harness's own session id as `agent_session_id`: `cmux://agent` links
/// (manaflow-ai/cmux#22096) resolve a live terminal by it.
#[test]
fn list_agents_and_agent_changed_carry_the_hook_session_id() {
    let mux = Mux::new_for_test("agent-session-id-wire", SurfaceOptions::default());
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let events = mux.subscribe();
    let hook = crate::agent_hooks::agent_hook_journal_ingress(
        "claude",
        "SessionStart",
        Some(&terminal_id.to_string()),
        json!({"session_id":"claude-session-1"}),
    )
    .unwrap();
    mux.append_journal_ingress(&hook, "test", "hook-1").unwrap();

    // The roster's owner folds the hook after the append answered.
    assert!(mux.settle_agent_roster_for_test(), "the agent roster's owner settles");
    let listed = cmd_frontend::list_agents(&mux, Some(surface.id), None).unwrap();
    let agents = listed["agents"].as_array().unwrap();
    assert_eq!(agents.len(), 1, "{listed}");
    assert_eq!(agents[0]["agent"], "claude", "{listed}");
    assert_eq!(agents[0]["agent_session_id"], "claude-session-1", "{listed}");
    // cmux#49392: the terminal's public id, by which the app finds every tab that shows it.
    assert_eq!(agents[0]["terminal_id"], terminal_id.as_str(), "{listed}");

    let changed = events
        .try_iter()
        .map(|event| subscribed_event_json(&event))
        .find(|event| event["event"] == "agent-changed")
        .expect("the hook publishes agent-changed");
    assert_eq!(changed["agent_session_id"], "claude-session-1", "{changed}");
    assert_eq!(changed["terminal_id"], terminal_id.as_str(), "{changed}");
    assert_eq!(changed["surface"], agents[0]["surface"], "{changed}");
}

/// cmux#67017: `list-agents` with `terminal` lists only that terminal's agent, with its last
/// prompt whole and whitespace folded (`last_prompt_text`), which the Computer Use bridge checks
/// an agent's `person_asked` words against; a full list never carries the whole text.
#[test]
fn list_agents_for_one_terminal_carries_its_last_prompt_whole() {
    let mux = Mux::new_for_test("agent-last-prompt-text", SurfaceOptions::default());
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let hook = crate::agent_hooks::agent_hook_journal_ingress(
        "claude",
        "SessionStart",
        Some(&terminal_id.to_string()),
        json!({"session_id":"claude-session-prompt"}),
    )
    .unwrap();
    mux.append_journal_ingress(&hook, "test", "hook-prompt-1").unwrap();
    assert!(mux.settle_agent_roster_for_test(), "the agent roster's owner settles");
    let long = format!("{} please take a screenshot of Notes", "context ".repeat(60));
    let _ = mux.note_agent_prompt(&terminal_id, &format!("{long}\n\n  thanks"));

    let one = cmd_frontend::list_agents_of(&mux, None, None, Some(terminal_id.as_str())).unwrap();
    let agents = one["agents"].as_array().unwrap();
    assert_eq!(agents.len(), 1, "{one}");
    let whole = agents[0]["last_prompt_text"].as_str().unwrap();
    assert!(whole.ends_with("please take a screenshot of Notes thanks"), "{whole}");
    // The hover card's line stays cut.
    assert!(agents[0]["last_prompt"].as_str().unwrap().chars().count() <= 200, "{one}");

    let all = cmd_frontend::list_agents(&mux, None, None).unwrap();
    assert!(all["agents"][0].get("last_prompt_text").is_none(), "{all}");
    let none = cmd_frontend::list_agents_of(&mux, None, None, Some("term_missing")).unwrap();
    assert_eq!(none["agents"], json!([]), "{none}");
}

/// Done-until-seen: a finished turn lists as `status: done` (the roster
/// `state` stays `idle`) until a frontend acknowledges the tab; reading the
/// list again does not clear it, and the next turn is `working` again.
#[test]
fn agent_status_done_until_seen_survives_reads_and_clears_on_ack() {
    let mux = Mux::new_for_test("agent-status-done-until-seen", SurfaceOptions::default());
    let surface = mux.new_workspace(None, None).unwrap();
    let terminal_id = surface.terminal_public_id().cloned().unwrap();
    let hook = |event: &str, key: &str| {
        let ingress = crate::agent_hooks::agent_hook_journal_ingress(
            "claude",
            event,
            Some(&terminal_id.to_string()),
            json!({"session_id":"claude-session-done"}),
        )
        .unwrap();
        mux.append_journal_ingress(&ingress, "test", key).unwrap();
        assert!(mux.settle_agent_roster_for_test(), "the agent roster's owner settles");
    };
    let listed = || {
        let listed = cmd_frontend::list_agents(&mux, Some(surface.id), None).unwrap();
        let agent = listed["agents"].as_array().unwrap().first().cloned().unwrap_or_default();
        (agent["state"].as_str().map(str::to_owned), agent["status"].as_str().map(str::to_owned))
    };
    let pair = |state: &str, status: &str| (Some(state.to_owned()), Some(status.to_owned()));

    hook("SessionStart", "done-1");
    assert_eq!(listed(), pair("idle", "idle"), "a new session has nothing unseen");
    hook("UserPromptSubmit", "done-2");
    assert_eq!(listed(), pair("working", "working"));
    hook("Stop", "done-3");
    assert_eq!(listed(), pair("idle", "done"), "the finished turn is not seen yet");
    assert_eq!(listed(), pair("idle", "done"), "a read must not clear done");

    mux.acknowledge_tab_notifications(surface.id).unwrap();
    assert_eq!(listed(), pair("idle", "idle"), "viewing the tab clears done");

    hook("UserPromptSubmit", "done-4");
    assert_eq!(listed(), pair("working", "working"));
}
#[test]
fn a_revisioned_delta_carries_its_registry_event_and_reads_no_registry_to_send() {
    let mux = test_mux();
    let events = mux.subscribe();
    let mutation = WorkspaceMutation::daemon_local("delta-origin-test");
    let placement = mux
        .create_empty_workspace_with_mutation(Some("w".into()), None, None, None, &mutation, false)
        .unwrap();
    let delta = loop {
        match events.recv_timeout(Duration::from_secs(5)).unwrap() {
            MuxEvent::TreeDelta(delta) if delta.workspace_revision.is_some() => break delta,
            _ => {}
        }
    };
    assert_eq!(delta.workspace_revision, Some(placement.revision));
    let event = mux.workspace_registry_event(placement.revision).unwrap().unwrap();

    // A subscriber builds the line while a commit holds the registry.
    let registry = mux.workspace_registry.lock().unwrap();
    let (built_tx, built_rx) = std::sync::mpsc::channel();
    let builder_mux = mux.clone();
    let builder = std::thread::spawn(move || {
        built_tx.send(tree_delta_json(&delta, &builder_mux)).unwrap();
    });
    let built = built_rx.recv_timeout(Duration::from_secs(2));
    drop(registry);
    builder.join().unwrap();
    let line = built.expect("the delta line waited for the registry lock");

    assert_eq!(line["event"], "workspace-added");
    assert_eq!(line["workspace_revision"], json!(placement.revision));
    assert_eq!(line["origin"], json!(event.origin));
    assert_eq!(line["mutation_id"], json!(event.mutation_id));
    assert_eq!(line["mutation_id"], json!(mutation.id));
}
