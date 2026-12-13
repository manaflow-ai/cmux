//! Projected terminal views: shared owners, geometry authority, exit detach, and size policy.

use super::*;

fn projected_terminal_view(mux: &Arc<Mux>, source: &Arc<Surface>) -> Arc<Surface> {
    let terminal_id =
        source.terminal_public_id().cloned().expect("test terminal has a public content identity");
    let pane = mux.with_state(|state| state.pane_of(source.id).unwrap());
    mux.resource_project_terminal_selected(
        crate::ResourceSelectors {
            terminal: Some(terminal_id.to_string()),
            ..Mux::ordinary_resource_selectors()
        },
        mux.ordinary_pane_selectors(pane).unwrap(),
        usize::MAX,
        None,
        None,
        &WorkspaceMutation::daemon_local("test-terminal-projection"),
    )
    .unwrap();
    mux.with_state(|state| {
        state
            .placements_of_content(&ContentPublicId::Terminal(terminal_id))
            .iter()
            .copied()
            .find(|placement| *placement != source.id)
            .and_then(|placement| state.surfaces.get(&placement))
            .cloned()
            .expect("projected terminal view is materialized")
    })
}

#[test]
fn projected_views_share_one_graphics_and_cell_pixel_owner() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    wait_for_kitty_image_budget(&mux);
    assert_eq!(mux.kitty_image_budget.lock().unwrap().entries.len(), 1);

    let projected = projected_terminal_view(&mux, &source);
    wait_for_kitty_image_budget(&mux);
    assert!(source.shares_terminal_runtime(&projected));
    assert_eq!(mux.kitty_image_budget.lock().unwrap().entries.len(), 1);

    let applications = Arc::new(AtomicUsize::new(0));
    *mux.cell_pixel_operation.lock().unwrap() = Some(Arc::new({
        let applications = applications.clone();
        move |surface, target, _deadline| {
            applications.fetch_add(1, Ordering::AcqRel);
            surface.set_cell_pixel_size(target.0, target.1).map(|changed| changed.then_some(0))
        }
    }));
    let update = mux.set_cell_pixel_size(9, 18);
    assert!(update.failures.is_empty());
    assert_eq!(applications.load(Ordering::Acquire), 1);
    assert_eq!(source.test_cell_pixel_size(), (9, 18));
    assert_eq!(projected.test_cell_pixel_size(), (9, 18));

    assert!(mux.close_surface(source.id).unwrap());
    wait_for_kitty_image_budget(&mux);
    assert_eq!(mux.kitty_image_budget.lock().unwrap().entries.len(), 1);

    close_terminal_runtime_for_test(&mux, &source);
    wait_for_kitty_image_budget(&mux);
    assert!(mux.kitty_image_budget.lock().unwrap().entries.is_empty());
}

// Shared sizing (docs/shared-terminal-sizing.md) replaced the explicit
// geometry-authority model: a view that joins is activity, so under the
// `latest` policy (the default, pinned here) the newest view with a viewport sets the grid,
// and a claim (focus or input) moves it back.
#[test]
fn terminal_views_follow_the_latest_activity() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.pin_latest_size_policy_for_test(surface.id);

    assert!(mux.resize_surface_for_client(surface.id, 0, 120, 40).unwrap());
    assert_eq!(surface.size(), (120, 40));
    assert!(mux.client_size_participates(surface.id, 0));
    assert_eq!(mux.claim_terminal_geometry(surface.id, 0), Some(false));

    assert!(mux.resize_surface_for_client(surface.id, 7, 60, 20).unwrap());
    assert_eq!(surface.size(), (60, 20));
    assert!(mux.client_size_participates(surface.id, 7));
    assert!(!mux.client_size_participates(surface.id, 0));

    // A later report from a non-owner is a viewport hint only.
    assert!(!mux.resize_surface_for_client(surface.id, 0, 130, 45).unwrap());
    assert_eq!(surface.size(), (60, 20));

    assert_eq!(mux.claim_terminal_geometry(surface.id, 0), Some(true));
    assert_eq!(surface.size(), (130, 45));
    assert!(!mux.client_size_participates(surface.id, 7));
    let state = mux.terminal_size_state(surface.id).unwrap();
    assert_eq!(state.owners, ["c0"]);
    assert_eq!(
        state.participants.iter().map(|row| row.participant.id.as_str()).collect::<Vec<_>>(),
        ["c0", "c7"]
    );
}

#[test]
fn geometry_authority_moves_between_views_of_one_terminal() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.pin_latest_size_policy_for_test(source.id);
    let projected = projected_terminal_view(&mux, &source);

    assert!(source.shares_terminal_runtime(&projected));
    assert!(mux.resize_surface_for_client(source.id, 0, 110, 35).unwrap());
    assert_eq!(source.size(), (110, 35));
    assert!(mux.resize_surface_for_client(projected.id, 0, 60, 20).unwrap());
    assert_eq!(source.size(), (60, 20));

    assert_eq!(mux.claim_terminal_geometry(source.id, 0), Some(true));
    assert_eq!(source.size(), (110, 35));
    assert_eq!(projected.size(), (110, 35));

    assert_eq!(mux.claim_terminal_geometry(projected.id, 0), Some(true));
    assert_eq!(source.size(), (60, 20));
    assert_eq!(projected.size(), (60, 20));
    assert!(!mux.client_size_participates(source.id, 0));
    assert!(mux.client_size_participates(projected.id, 0));
}

/// A program that prints a burst of BEL bytes (`yes $'\a'`, `cat` of a binary file) never
/// overflows an event subscriber. Before, every bell was its own pending event, so 4096 bells
/// between two reads of a subscriber closed its mailbox: the client stream ended with an
/// overflow and the apps event thread stopped for good.
#[test]
fn a_bell_burst_never_overflows_a_subscriber() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    let events = mux.subscribe();
    for _ in 0..10_000 {
        mux.emit_terminal_bell(source.id);
    }
    mux.emit_terminal_title(source.id, Arc::from("after the bells"));
    assert!(!events.overflowed(), "a bell burst closed the subscriber");
    let mut bells = 0;
    let mut title = false;
    while let Ok(event) = events.try_recv() {
        match event {
            MuxEvent::Bell(surface) if surface == source.id => bells += 1,
            MuxEvent::TitleChanged { surface, .. } if surface == source.id => title = true,
            _ => {}
        }
    }
    assert!(bells >= 1, "the bell still arrives");
    assert!(bells <= 2, "a burst is one pending bell, not {bells}");
    assert!(title, "events after the burst still arrive");
}

#[test]
fn terminal_runtime_events_fan_out_only_to_materialized_views() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    let projected = projected_terminal_view(&mux, &source);
    let events = mux.subscribe();
    let expected = HashSet::from([source.id, projected.id]);

    let collect_two = |map: fn(MuxEvent) -> Option<SurfaceId>| {
        (0..2)
            .map(|_| events.recv_timeout(Duration::from_secs(1)).unwrap())
            .filter_map(map)
            .collect::<HashSet<_>>()
    };

    mux.emit_terminal_output(source.id);
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::SurfaceOutput(surface) => Some(surface),
            _ => None,
        }),
        expected
    );
    mux.emit_terminal_title(source.id, Arc::from("shared title"));
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::TitleChanged { surface, .. } => Some(surface),
            _ => None,
        }),
        expected
    );
    mux.emit_terminal_bell(source.id);
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::Bell(surface) => Some(surface),
            _ => None,
        }),
        expected
    );
    mux.emit_terminal_resized(source.id, 100, 30, Some(7));
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::SurfaceResized { surface, .. } => Some(surface),
            _ => None,
        }),
        expected
    );
    mux.emit_terminal_scroll(source.id, 4, false);
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::ScrollChanged { surface, .. } => Some(surface),
            _ => None,
        }),
        expected
    );
    mux.emit_terminal_exited(source.id);
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::SurfaceExited(surface, _) => Some(surface),
            _ => None,
        }),
        expected
    );

    mux.set_default_colors(DefaultColors {
        fg: Some(crate::Rgb { r: 0x11, g: 0x22, b: 0x33 }),
        ..Default::default()
    });
    assert_eq!(
        collect_two(|event| match event {
            MuxEvent::SurfaceOutput(surface) => Some(surface),
            _ => None,
        }),
        expected
    );
    assert!(matches!(events.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty)));

    mux.remove_surface_runtime_for_test(source.id).unwrap();
    mux.remove_surface_runtime_for_test(projected.id).unwrap();
    mux.emit_terminal_output(source.id);
    assert!(matches!(events.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty)));
}

#[cfg(unix)]
/// The Mac holds only public `term_…` ids. A running terminal whose views
/// were all closed stays attachable only if `resolve-terminal` answers for
/// that id: the compatibility tree lists tabs, not terminals, so a
/// detached terminal was unresolvable by construction (#12362).
#[test]
fn resolve_terminal_accepts_the_public_id_of_a_detached_terminal() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    let public_id = source
        .terminal_public_id()
        .cloned()
        .expect("hosted terminal has a public content identity");
    let host = mux
        .resource_terminal_host_identity(&source)
        .expect("hosted terminal has a durable process identity");
    let workspace = mux.surface_workspace(source.id).expect("the new workspace hosts the terminal");
    mux.create_empty_workspace(None, Some("018f6e21-7b70-7e70-8000-000000012362".into()), None)
        .unwrap();
    assert!(mux.close_workspace_at_revision(workspace, None).unwrap().is_some());
    assert_eq!(mux.resolve_terminal(&host.terminal_id).unwrap().unwrap().surface, None);
    assert!(
        mux.surface(source.id).is_some(),
        "closing a workspace detaches its terminals; it never kills them"
    );

    let resolved = mux
        .resolve_terminal(public_id.as_str())
        .expect("a public terminal id is a valid resolver input")
        .expect("the detached terminal is still registered");
    assert_eq!(resolved.terminal.terminal_id, host.terminal_id);
    assert_eq!(resolved.terminal.lifecycle, TerminalLifecycle::Running);
    assert_eq!(resolved.surface, None);
}

#[cfg(unix)]
/// A phone that reads the second slim row (`list-workspaces-slim-v2`) holds no terminal id: it
/// names a tab's terminal by the tab (`terminal-by-tab-v1`). The tab resolves to its own slot,
/// its terminal, and every tab that shows that terminal.
#[test]
fn a_tab_resolves_to_its_slot_its_terminal_and_the_tabs_that_show_it() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    let tab_of = |surface: SurfaceId| {
        mux.with_state(|state| state.resource_indexes.tab_ids[&surface].as_str().to_string())
    };
    let tab = tab_of(source.id);
    let public_id = source.terminal_public_id().cloned().unwrap();
    let alone = mux.terminal_of_tab(&tab).expect("the tab shows a terminal");
    assert_eq!(alone.surface, source.id);
    assert_eq!(alone.terminal, public_id.as_str());
    assert_eq!(alone.tabs, [tab.clone()]);

    let projected = projected_terminal_view(&mux, &source);
    let second = tab_of(projected.id);
    let shared = mux.terminal_of_tab(&second).expect("the second view's tab");
    assert_eq!(shared.surface, projected.id);
    assert_eq!(shared.terminal, public_id.as_str());
    let mut tabs = shared.tabs.clone();
    tabs.sort();
    let mut both = vec![tab, second];
    both.sort();
    assert_eq!(tabs, both, "both tabs show it");

    assert_eq!(mux.terminal_of_tab(&format!("tab_{:032x}", 0xdead_u64)), None, "an unknown tab");
    assert_eq!(mux.terminal_of_tab("not a tab id"), None);
}

#[test]
fn hosted_terminal_exit_atomically_detaches_every_projected_view() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    let projected = projected_terminal_view(&mux, &source);
    let terminal_id = source
        .terminal_public_id()
        .cloned()
        .expect("hosted terminal has a public content identity");
    let host = mux
        .resource_terminal_host_identity(&source)
        .expect("hosted terminal has a durable process identity");
    let runtime_id = source.terminal_runtime_id().expect("hosted terminal has a runtime");
    let placements = HashSet::from([source.id, projected.id]);
    let tab_ids = mux.with_state(|state| {
        placements
            .iter()
            .map(|surface| state.resource_indexes.tab_ids[surface].clone())
            .collect::<Vec<_>>()
    });
    let before_revision = mux.workspace_registry.lock().unwrap().resource_revision().unwrap();
    let events = mux.subscribe();

    source.record_process_end_for_test(TerminalExit::now(
        crate::terminal_host_protocol::TerminalExitOutcome::Exit { code: 0 },
    ));
    mux.surface_exited(source.id);

    mux.with_state(|state| {
        assert!(
            state.placements_of_content(&ContentPublicId::Terminal(terminal_id.clone())).is_empty(),
            "an exited runtime retained a projected view"
        );
        assert!(
            !state.terminal_catalog.contains_key(&terminal_id),
            "an exited runtime remained catalog-owned"
        );
        assert!(
            !state.terminal_catalog_by_runtime.contains_key(&runtime_id),
            "an exited runtime retained its reverse catalog entry"
        );
    });
    let resolved = mux.resolve_terminal(&host.terminal_id).unwrap().unwrap();
    assert_eq!(resolved.surface, None);
    assert_eq!(resolved.terminal.lifecycle, TerminalLifecycle::Exited);
    let waited = mux.wait_for_terminal_exit(&terminal_id, Some(Duration::ZERO)).unwrap();
    assert_eq!(waited["state"], "exited");

    let batches = mux.resource_events_after(before_revision).unwrap().batches;
    assert_eq!(batches.len(), 1, "exit lifecycle and topology split across revisions");
    let changes = batches[0].changes.as_array().unwrap();
    let exited_row = changes
        .iter()
        .find(|change| {
            change["kind"] == "upsert"
                && change["resource"] == "terminal"
                && change["id"] == terminal_id.as_str()
        })
        .expect("atomic exit publishes the exited terminal row")["value"]
        .clone();
    let snapshot = crate::resource_api::public_session_snapshot(&mux).unwrap();
    let snapshot_row = snapshot["terminals"]
        .as_array()
        .unwrap()
        .iter()
        .find(|terminal| terminal["id"] == terminal_id.as_str())
        .expect("the exited terminal stays in the snapshot")
        .clone();
    for key in ["tab_id", "tab_ids"] {
        assert_eq!(
            exited_row[key], snapshot_row[key],
            "the exit delta and the snapshot at its revision disagree on {key}"
        );
    }
    assert_eq!(exited_row["tab_ids"], serde_json::json!([]));
    for tab_id in tab_ids {
        assert!(
            changes.iter().any(|change| {
                change["kind"] == "delete"
                    && change["resource"] == "tab"
                    && change["id"] == tab_id.as_str()
            }),
            "atomic exit omitted projected tab {tab_id}"
        );
    }

    let deadline = Instant::now() + Duration::from_secs(1);
    let mut exited = HashSet::new();
    while exited != placements {
        assert!(Instant::now() < deadline, "not every projected view observed terminal exit");
        if let Ok(MuxEvent::SurfaceExited(surface, _)) =
            events.recv_timeout(Duration::from_millis(20))
        {
            exited.insert(surface);
        }
    }
    mux.shutdown();
}

#[test]
fn receipted_creation_atomically_uses_client_local_fallback_and_replays_it() {
    let mux = test_mux();
    let fallback = mux.new_workspace(None, Some((80, 24))).unwrap();
    let fallback_pane = mux.with_state(|state| state.pane_of(fallback.id).unwrap());
    let primary = mux.split(fallback_pane, SplitDir::Right, Some((40, 24))).unwrap();
    let primary_pane = mux.with_state(|state| state.pane_of(primary.id).unwrap());
    let candidates = vec![
        mux.resource_selectors_for_pane(Some(primary_pane)).unwrap(),
        mux.resource_selectors_for_pane(Some(fallback_pane)).unwrap(),
    ];
    assert!(mux.close_pane(primary_pane).unwrap());

    let mutation = WorkspaceMutation::daemon(
        "selector-fallback-receipt-00000001".to_string(),
        "selector-fallback-test".to_string(),
    )
    .unwrap();
    let fields = Map::from_iter([
        ("direction".to_string(), serde_json::json!("right")),
        ("cols".to_string(), serde_json::json!(40)),
        ("rows".to_string(), serde_json::json!(24)),
    ]);
    let (created, replayed) = mux
        .receipted_surface_creation(
            ResourceOperation::PaneSplit,
            candidates.clone(),
            fields.clone(),
            &mutation,
        )
        .unwrap();
    assert!(!replayed);
    assert_ne!(created, fallback.id);
    assert!(mux.with_state(|state| state.pane_of(created).is_some()));

    assert!(mux.close_pane(fallback_pane).unwrap());
    let (replayed_surface, replayed) = mux
        .receipted_surface_creation(ResourceOperation::PaneSplit, candidates, fields, &mutation)
        .unwrap();
    assert!(replayed);
    assert_eq!(replayed_surface, created);
    mux.close_surface(created).unwrap();
}

#[test]
fn receipted_creation_rejects_fallbacks_that_drop_to_backend_selection() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    let pane = mux.with_state(|state| state.pane_of(surface.id).unwrap());
    let pane_selectors = mux.resource_selectors_for_pane(Some(pane)).unwrap();
    let session_selectors = crate::ResourceSelectors {
        machine: pane_selectors.machine.clone(),
        session: pane_selectors.session.clone(),
        ..crate::ResourceSelectors::default()
    };
    let mutation = WorkspaceMutation::daemon(
        "selector-fallback-receipt-00000002".to_string(),
        "selector-fallback-test".to_string(),
    )
    .unwrap();

    let error = mux
        .receipted_surface_creation(
            ResourceOperation::TabCreateTerminal,
            vec![pane_selectors, session_selectors],
            Map::new(),
            &mutation,
        )
        .unwrap_err();

    assert_eq!(error.to_string(), "creation selector fallbacks require pane selectors");
    assert_eq!(mux.with_state(|state| state.surfaces.len()), 1);
    mux.close_surface(surface.id).unwrap();
}

#[cfg(unix)]
#[test]
fn failed_atomic_exit_retries_without_exposing_partial_topology() {
    const TERMINAL: &str = "0000000000004000800000000000003f";
    const INCARNATION: &str = "1000000000004000800000000000003f";
    let mux = test_mux();
    let workspace = mux
        .create_empty_workspace(
            Some("failed-atomic-exit".into()),
            Some("018f6e21-7b70-7e70-8000-00000000103f".into()),
            None,
        )
        .unwrap();
    let surface =
        mux.seed_running_terminal_for_test(TERMINAL, INCARNATION, &workspace.key).unwrap();
    let public_id =
        mux.workspace_registry.lock().unwrap().terminal_resource_id(TERMINAL).unwrap().unwrap();
    mux.workspace_registry.lock().unwrap().set_resource_patch_failure(true).unwrap();

    mux.surface(surface).unwrap().record_process_end_for_test(TerminalExit::now(
        crate::terminal_host_protocol::TerminalExitOutcome::Exit { code: 0 },
    ));
    mux.surface_exited(surface);

    mux.with_state(|state| {
        assert_eq!(
            state.placements_of_content(&ContentPublicId::Terminal(public_id.clone())),
            &[surface],
            "failed transaction exposed a partial detach"
        );
        assert!(state.terminal_catalog.contains_key(&public_id));
    });
    assert_eq!(
        mux.workspace_registry
            .lock()
            .unwrap()
            .terminal_record(TERMINAL)
            .unwrap()
            .unwrap()
            .lifecycle,
        TerminalLifecycle::Running
    );
    assert!(mux.terminal_exit_detaches.contains(TERMINAL));

    mux.workspace_registry.lock().unwrap().set_resource_patch_failure(false).unwrap();
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        let detached = mux.resolve_terminal(TERMINAL).unwrap().unwrap().surface.is_none();
        let retry_finished = !mux.terminal_exit_detaches.contains(TERMINAL);
        if detached && retry_finished {
            break;
        }
        assert!(Instant::now() < deadline, "atomic exit retry did not detach the terminal");
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(
        mux.resolve_terminal(TERMINAL).unwrap().unwrap().terminal.lifecycle,
        TerminalLifecycle::Exited
    );
    assert!(
        mux.terminal_exit_detaches.wait_until_finished(TERMINAL, deadline),
        "terminal detach retry worker did not release its ownership"
    );
}

#[test]
fn opting_out_holds_the_grid_until_automatic_sizing_is_restored() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();

    mux.resize_surface_for_client(surface.id, 0, 100, 30).unwrap();
    assert_eq!(surface.size(), (100, 30));

    // `counts_override:false` (legacy "disable sizing") leaves nobody
    // counting, so the grid is held rather than resized.
    assert_eq!(mux.set_client_size_participation(surface.id, 0, false), Some(true));
    assert!(!mux.resize_surface_for_client(surface.id, 0, 70, 20).unwrap());
    assert_eq!(surface.size(), (100, 30));
    let state = mux.terminal_size_state(surface.id).unwrap();
    assert_eq!(state.reason, TerminalSizingReason::Held);

    assert_eq!(mux.release_terminal_geometry(surface.id), Some(true));
    assert_eq!(surface.size(), (70, 20));
}

#[test]
fn the_in_process_frontend_joins_shared_sizing_with_a_device_name() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();

    mux.resize_surface_for_client(surface.id, 0, 100, 30).unwrap();

    let id = mux.terminal_view_participant_id(surface.id, 0).unwrap();
    let state = mux.terminal_size_state(surface.id).unwrap();
    let participant = &state.participant(&id).unwrap().participant;
    assert_eq!(participant.device_kind, TerminalDeviceKind::Tui);
    assert!(
        participant.device_name.as_deref().is_some_and(|name| !name.is_empty()),
        "other viewers name this TUI after its host, or cmux-tui"
    );
}

#[test]
fn removing_the_owner_viewport_elects_the_next_owner() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.pin_latest_size_policy_for_test(source.id);
    let projected = projected_terminal_view(&mux, &source);

    mux.resize_surface_for_client(source.id, 7, 55, 18).unwrap();
    mux.resize_surface_for_client(projected.id, 0, 96, 28).unwrap();
    assert_eq!(source.size(), (96, 28));
    assert!(mux.client_size_participates(projected.id, 0));

    // The owner leaves; the grid follows the remaining view instead of
    // freezing at the departed owner's size.
    mux.remove_surface_size_client(projected.id, 0);
    assert_eq!(source.size(), (55, 18));
    assert!(!mux.client_size_participates(projected.id, 0));
    assert!(mux.client_size_participates(source.id, 7));
    let state = mux.terminal_size_state(source.id).unwrap();
    assert_eq!(state.owners, ["c7"]);
    assert_eq!(state.reason, TerminalSizingReason::Latest);
}

#[test]
fn only_owner_reports_seed_future_terminal_geometry() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();

    mux.resize_surface_for_client(source.id, 0, 111, 33).unwrap();
    assert_eq!(mux.new_workspace(None, None).unwrap().size(), (111, 33));

    mux.resize_surface_for_client(source.id, 7, 50, 15).unwrap();
    assert_eq!(mux.set_terminal_size_counts(source.id, "c7", Some(false)), Some(true));
    assert_eq!(source.size(), (111, 33));
    assert_eq!(mux.new_workspace(None, None).unwrap().size(), (111, 33));
}

#[test]
fn terminal_size_policy_changes_publish_size_state() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.pin_latest_size_policy_for_test(surface.id);
    let workspace = mux.surface_workspace(surface.id).unwrap();
    mux.resize_surface_for_client(surface.id, 0, 150, 30).unwrap();
    mux.resize_surface_for_client(surface.id, 7, 118, 42).unwrap();
    assert_eq!(surface.size(), (118, 42));
    let events = mux.subscribe();

    mux.set_workspace_size_policy(
        workspace,
        Some(TerminalSizingPolicy::new(
            crate::sizing_policy::TerminalSizingMode::Smallest,
            Vec::new(),
            None,
        )),
    )
    .unwrap();
    assert_eq!(surface.size(), (118, 30));
    let published = (0..8)
        .filter_map(|_| events.recv_timeout(Duration::from_secs(1)).ok())
        .find_map(|event| match event {
            MuxEvent::SizeStateChanged { surface: event_surface, state, .. }
                if event_surface == surface.id =>
            {
                Some(state)
            }
            _ => None,
        })
        .expect("policy change publishes size state");
    assert_eq!(published.reason, TerminalSizingReason::Smallest);
    assert_eq!(published.owners, ["c0", "c7"]);
    let generation = published.generation;

    // A terminal override beats the workspace default.
    let state = mux
        .set_terminal_size_policy(
            surface.id,
            Some(TerminalSizingPolicy::new(
                crate::sizing_policy::TerminalSizingMode::Fixed,
                Vec::new(),
                Some(TerminalGridSize::new(100, 25)),
            )),
        )
        .unwrap();
    assert_eq!(state.generation, generation + 1);
    assert_eq!(state.reason, TerminalSizingReason::Fixed);
    assert_eq!(surface.size(), (100, 25));

    // Clearing the override falls back to the workspace default.
    let state = mux.set_terminal_size_policy(surface.id, None).unwrap();
    assert_eq!(state.reason, TerminalSizingReason::Smallest);
    assert_eq!(surface.size(), (118, 30));
}

#[test]
fn moving_a_terminal_between_workspaces_refreshes_the_workspace_size_policy() {
    let mux = test_mux();
    let source = mux.new_workspace(Some("source".into()), Some((80, 24))).unwrap();
    let source_workspace = mux.surface_workspace(source.id).unwrap();
    mux.resize_surface_for_client(source.id, 0, 120, 40).unwrap();
    mux.set_workspace_size_policy(
        source_workspace,
        Some(TerminalSizingPolicy::new(
            crate::sizing_policy::TerminalSizingMode::Fixed,
            Vec::new(),
            Some(TerminalGridSize::new(90, 20)),
        )),
    )
    .unwrap();
    assert_eq!(source.size(), (90, 20));

    let destination = mux.create_empty_workspace(Some("destination".into()), None, None).unwrap();
    mux.move_tab_to_workspace(source.id, Some(destination.workspace)).unwrap();
    assert_eq!(source.size(), (120, 40), "moving out drops the old fixed default immediately");

    mux.set_workspace_size_policy(
        destination.workspace,
        Some(TerminalSizingPolicy::new(
            crate::sizing_policy::TerminalSizingMode::Fixed,
            Vec::new(),
            Some(TerminalGridSize::new(70, 18)),
        )),
    )
    .unwrap();
    assert_eq!(source.size(), (70, 18));

    mux.move_tab_to_workspace(source.id, Some(source_workspace)).unwrap();
    assert_eq!(
        source.size(),
        (90, 20),
        "moving back adopts the destination workspace default immediately"
    );

    let occupied = mux.new_workspace(Some("occupied".into()), Some((80, 24))).unwrap();
    let occupied_workspace = mux.surface_workspace(occupied.id).unwrap();
    mux.set_workspace_size_policy(
        occupied_workspace,
        Some(TerminalSizingPolicy::new(
            crate::sizing_policy::TerminalSizingMode::Fixed,
            Vec::new(),
            Some(TerminalGridSize::new(60, 16)),
        )),
    )
    .unwrap();
    mux.move_tab_to_workspace(source.id, Some(occupied_workspace)).unwrap();
    assert_eq!(source.size(), (60, 16), "moving into an occupied workspace refreshes too");

    let dragged = mux.new_workspace(Some("dragged-to".into()), Some((80, 24))).unwrap();
    let dragged_workspace = mux.surface_workspace(dragged.id).unwrap();
    mux.set_workspace_size_policy(
        dragged_workspace,
        Some(TerminalSizingPolicy::new(
            crate::sizing_policy::TerminalSizingMode::Fixed,
            Vec::new(),
            Some(TerminalGridSize::new(55, 14)),
        )),
    )
    .unwrap();
    let dragged_pane = mux.with_state(|state| state.pane_of(dragged.id).unwrap());
    mux.move_tab_to_split_as(
        &Actor::Daemon,
        source.id,
        dragged_pane,
        TabDropEdge::Right,
        None,
        false,
        None,
    )
    .unwrap();
    assert_eq!(source.size(), (55, 14), "cross-workspace tab drags refresh too");
}

#[test]
fn projected_terminal_moves_refresh_the_workspace_size_policy() {
    let mux = test_mux();
    let source = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.resize_surface_for_client(source.id, 0, 120, 40).unwrap();
    let destination = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.set_workspace_size_policy(
        mux.surface_workspace(destination.id).unwrap(),
        Some(TerminalSizingPolicy::new(
            crate::sizing_policy::TerminalSizingMode::Fixed,
            Vec::new(),
            Some(TerminalGridSize::new(60, 16)),
        )),
    )
    .unwrap();
    let terminal = source.terminal_public_id().unwrap().to_string();
    let destination_pane = mux.with_state(|state| state.pane_of(destination.id).unwrap());
    let commit = mux
        .resource_project_terminal_selected(
            crate::ResourceSelectors {
                terminal: Some(terminal.clone()),
                ..Mux::ordinary_resource_selectors()
            },
            mux.ordinary_pane_selectors(destination_pane).unwrap(),
            usize::MAX,
            None,
            None,
            &WorkspaceMutation::daemon_local("sizing-project"),
        )
        .unwrap();
    assert_eq!(source.size(), (60, 16), "a projection applies its workspace default before attach");
    let source_pane = mux.with_state(|state| state.pane_of(source.id).unwrap());
    mux.resource_move_terminal_selected(
        crate::ResourceSelectors {
            tab: Some(commit.result["tab"].as_str().unwrap().to_string()),
            terminal: Some(terminal),
            ..Mux::ordinary_resource_selectors()
        },
        mux.ordinary_pane_selectors(source_pane).unwrap(),
        usize::MAX,
        None,
        &WorkspaceMutation::daemon_local("sizing-move-projection"),
    )
    .unwrap();
    assert_eq!(source.size(), (120, 40), "moving the last projection out releases the default");
}

// Resize audit (2026-10-19), bug A: `apply_terminal_grid` records the
// engine decision in `applied` before it resizes and ignores the error. A
// failed grow-back after a viewer leaves therefore never retries: the owner's
// next identical report sees `applied == target` and returns as a no-op, and
// the TUI never re-reports (its `resize_needed` compares its own report).
#[test]
fn resize_audit_failed_grow_back_after_viewer_leaves_is_retried() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();

    mux.resize_surface_for_client(surface.id, 0, 100, 40).unwrap();
    mux.resize_surface_for_client(surface.id, 7, 60, 20).unwrap();
    assert_eq!(surface.size(), (60, 20), "the default smallest policy fits both views");

    // The small viewer leaves while one PTY resize fails transiently.
    surface.fail_next_test_master_resize();
    mux.remove_surface_size_client(surface.id, 7);
    assert_eq!(surface.size(), (60, 20), "the injected failure kept the old grid");

    // The remaining owner reports its unchanged viewport again.
    mux.resize_surface_for_client(surface.id, 0, 100, 40).unwrap();
    assert_eq!(
        surface.size(),
        (100, 40),
        "the terminal never grows back to the only remaining viewer after one failed resize"
    );
}

// Resize audit (2026-10-19): `clamp_terminal_size` accepts up to 10000
// columns, but `PtyGeometry::pty_size` rejects the whole resize when
// `cols * cell_width` overflows `u16` (ws_xpixel) instead of saturating the
// pixel size. At the default 8 px cell, 8192+ columns cannot be applied.
#[test]
fn resize_audit_wide_grid_saturates_pixel_size_instead_of_failing() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    let result = mux.resize_surface_for_client(surface.id, 0, 8200, 24);
    assert!(result.is_ok(), "accepted grid size was rejected: {result:?}");
    assert_eq!(surface.size(), (8200, 24));
}

// Resize audit item 5: the hosted path refuses a grid over
// `TERMINAL_CELL_AREA_MAX` cells, but the mux clamp and the local path
// accept it, so the same request fails or succeeds by terminal kind. The
// mux clamp is the one rule: it keeps the columns and caps the rows.
#[test]
fn resize_audit_grid_over_the_cell_area_limit_is_clamped_on_the_local_path() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.resize_surface_for_client(surface.id, 0, 10_000, 401).unwrap();
    assert_eq!(surface.size(), (10_000, 400), "the grid holds at most 4,000,000 cells");
}

// Resize audit item 7: the sizing engine clamps a viewport to 2 columns,
// but a sized creation went through the mux clamp (1 column), so the same
// report made a 1-column or a 2-column grid by entry point.
#[test]
fn resize_audit_sized_creation_uses_the_sizing_engine_minimum() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((1, 24))).unwrap();
    assert_eq!(surface.size(), (2, 24));
    mux.resize_surface_for_client(surface.id, 0, 1, 24).unwrap();
    assert_eq!(surface.size(), (2, 24));
}

/// The sidebar view's terminal runs inside the daemon, so it follows the one size rule
/// (`clamp_terminal_size`) like every other terminal: a client's 10000 x 401 (just over the
/// 4,000,000-cell limit; any u16 pair was accepted) is clamped on spawn and on a v2 resize.
/// Before, both paths applied only `max(1)`, so a 65535 x 65535 request built a grid of
/// 4.29e9 cells in the daemon while the state lock was held.
#[test]
fn sidebar_view_sizes_follow_the_cell_area_limit() {
    let mux = test_mux();
    mux.configure_sidebar_plugin(Some(SidebarPluginOptions {
        command: vec!["/bin/cat".to_string()],
        cwd: None,
    }));
    let status = mux.ensure_sidebar_plugin(10_000, 401, false);
    let surface = mux.surface(status.surface.expect("the sidebar view runs")).unwrap();
    assert_eq!(surface.size(), (10_000, 400), "spawned over the cell-area limit");

    let context = mux.local_resource_context().unwrap();
    let sidebar_id = crate::sidebar_resource::sidebar_view_id(&context.session_id).unwrap();
    let selectors = crate::ResourceSelectors {
        sidebar_view: Some("current".into()),
        ..Mux::ordinary_resource_selectors()
    };
    let resize = WorkspaceMutation::daemon_local("sidebar-resize-over-limit");
    let commit = mux
        .resource_resize_sidebar_selected(selectors, &sidebar_id, 10_000, 450, None, &resize)
        .unwrap();
    assert_eq!(surface.size(), (10_000, 400), "resized over the cell-area limit");
    assert_eq!(commit.result["rows"], 400, "the committed row says the clamped size");
}
