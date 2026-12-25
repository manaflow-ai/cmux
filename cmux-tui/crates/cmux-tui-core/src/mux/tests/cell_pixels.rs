//! Cell pixel metrics during terminal spawn, client reports and failures.

use super::*;

// Model the server's prepared geometry-owner report. Lease selection itself
// is covered by the server tests. The mux still has to arbitrate among clients.
fn report_cell_pixels(
    mux: &Mux,
    surface: SurfaceId,
    client: u64,
    grid: (u16, u16),
    cell: (u16, u16),
) -> anyhow::Result<bool> {
    let _lifecycle = mux.lock_client_sizing_lifecycle();
    let previous = mux.client_surface_size(surface, client);
    mux.resize_surface_for_prepared_control_client_with_metrics(
        surface,
        client,
        grid,
        None,
        Some((previous != Some(grid), None, None, previous)),
        Some(cell),
    )
    .map(|report| report.accepted)
}

#[test]
fn owner_cell_pixels_update_at_constant_grid_and_deduplicate_the_whole_report() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    let client = mux.clients.attach_test_stream(surface.id);
    let report = |cell| report_cell_pixels(&mux, surface.id, client, (100, 30), cell).unwrap();
    let revision = surface.terminal_stream_revision().unwrap();
    assert!(report((13, 21)));
    assert_eq!(surface.terminal_stream_revision().unwrap(), revision + 1);
    let master = surface.test_master_size();
    assert_eq!(
        (master.cols, master.rows, master.pixel_width, master.pixel_height),
        (100, 30, 1300, 630)
    );
    assert!(report((12, 20)));
    assert!(!report((12, 20)));
    assert_eq!(surface.terminal_stream_revision().unwrap(), revision + 2);
    let master = surface.test_master_size();
    assert_eq!((master.pixel_width, master.pixel_height), (1200, 600));
    assert_eq!(mux.cell_pixel_size(), (8, 16));
    assert!(mux.resize_surface_for_client(surface.id, client, 90, 25).unwrap());
    assert_eq!(surface.test_cell_pixel_size(), (12, 20), "a legacy resize keeps the scale");
}

#[test]
fn owner_cell_pixels_roll_back_the_report_and_pty_on_failure() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    let client = mux.clients.attach_test_stream(surface.id);
    let report = |grid, cell| report_cell_pixels(&mux, surface.id, client, grid, cell);
    for grid in [(100, 30), (80, 24)] {
        let before = mux.terminal_size_state(surface.id);
        surface.fail_next_test_master_resize();
        assert!(report(grid, (13, 21)).is_err());
        assert_eq!(mux.terminal_size_state(surface.id), before);
        assert_eq!(mux.client_surface_size(surface.id, client), None);
        assert_eq!(surface.size(), (80, 24));
        assert_eq!(surface.test_cell_pixel_size(), (8, 16));
        let master = surface.test_master_size();
        assert_eq!((master.pixel_width, master.pixel_height), (640, 384));
    }
    assert!(report((80, 24), (13, 21)).unwrap());
    let before = mux.terminal_size_state(surface.id);
    surface.fail_next_test_master_resize();
    assert!(report((100, 30), (12, 20)).is_err());
    assert_eq!(mux.terminal_size_state(surface.id), before);
    assert_eq!(mux.client_surface_size(surface.id, client), Some((80, 24)));
    assert_eq!(surface.test_cell_pixel_size(), (13, 21));
    assert!(report((100, 30), (12, 20)).unwrap());
}

#[test]
fn owner_cell_pixels_require_a_fresh_report_from_the_actual_owner() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    mux.pin_latest_size_policy_for_test(surface.id);
    let first = mux.clients.attach_test_stream(surface.id);
    let second = mux.clients.attach_test_stream(surface.id);
    let report =
        |client, cell| report_cell_pixels(&mux, surface.id, client, (80, 24), cell).unwrap();
    assert!(report(first, (9, 18)));
    assert!(report(second, (13, 21)));
    assert!(!report(first, (12, 20)), "the same grid does not confer ownership");
    assert_eq!(surface.test_cell_pixel_size(), (13, 21));
    assert_eq!(mux.claim_terminal_geometry(surface.id, first), Some(true));
    assert_eq!(surface.test_cell_pixel_size(), (13, 21), "a claim cannot replay old metrics");
    assert!(report(first, (12, 20)));

    let policy = TerminalSizingPolicy::new(
        crate::sizing_policy::TerminalSizingMode::Smallest,
        Vec::new(),
        None,
    );
    let state = mux.set_terminal_size_policy(surface.id, Some(policy)).unwrap();
    assert_eq!(state.owners.len(), 2);
    assert!(!report(first, (7, 14)), "joint owners have no single display scale");
    assert_eq!(surface.test_cell_pixel_size(), (12, 20));
}

#[test]
fn cell_pixel_metric_publishes_only_after_existing_surface_fanout() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    let observed_at_publish = Arc::new(Mutex::new(Vec::new()));
    *mux.cell_pixel_before_publish.lock().unwrap() = Some(Arc::new({
        let observed_at_publish = observed_at_publish.clone();
        move |metric| observed_at_publish.lock().unwrap().push(metric)
    }));

    let update = mux.set_cell_pixel_size(9, 18);

    assert_eq!(*observed_at_publish.lock().unwrap(), vec![(8, 16)]);
    assert_eq!(mux.cell_pixel_size(), (9, 18));
    assert_eq!(surface.test_cell_pixel_size(), (9, 18));
    assert_eq!(update.resizes, vec![(surface.id, (80, 24), 0)]);
    assert!(update.failures.is_empty());
}

#[test]
fn unchanged_cell_pixel_result_must_match_the_requested_metric() {
    let mux = test_mux();
    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();
    *mux.cell_pixel_operation.lock().unwrap() = Some(Arc::new(|_, _, _| Ok(None)));

    let update = mux.set_cell_pixel_size(9, 18);

    assert!(update.resizes.is_empty());
    assert_eq!(update.failures.len(), 1);
    assert_eq!(update.failures[0].surface, surface.id);
    assert!(
        update.failures[0].error.contains("did not converge"),
        "unexpected failure: {}",
        update.failures[0].error
    );
    assert_eq!(mux.cell_pixel_size(), (8, 16));
    assert_eq!(surface.test_cell_pixel_size(), (8, 16));
}

#[test]
fn terminal_spawn_releases_cell_pixel_lifecycle_and_reconciles_before_publish() {
    let mux = test_mux();
    let observed_unlocked = Arc::new(Mutex::new(Vec::new()));
    *mux.terminal_spawn_after_cell_pixel_snapshot.lock().unwrap() = Some(Arc::new({
        let mux = Arc::downgrade(&mux);
        let observed_unlocked = observed_unlocked.clone();
        move |unlocked| {
            observed_unlocked.lock().unwrap().push(unlocked);
            if unlocked {
                mux.upgrade().unwrap().set_cell_pixel_size(9, 18);
            }
        }
    }));

    let surface = mux.new_workspace(None, Some((80, 24))).unwrap();

    assert_eq!(*observed_unlocked.lock().unwrap(), vec![true]);
    assert_eq!(mux.cell_pixel_size(), (9, 18));
    assert_eq!(surface.test_cell_pixel_size(), (9, 18));
}

fn spawn_terminal_with_cell_pixel_failure(
    mux: &Arc<Mux>,
    fail_exit_persistence: bool,
) -> (String, anyhow::Result<Arc<Surface>>) {
    *mux.terminal_spawn_after_cell_pixel_snapshot.lock().unwrap() = Some(Arc::new({
        let mux = Arc::downgrade(mux);
        move |unlocked| {
            assert!(unlocked, "terminal spawn retained the cell-pixel lifecycle lock");
            mux.upgrade().unwrap().set_cell_pixel_size(9, 18);
        }
    }));
    *mux.terminal_spawn_before_cell_pixel_reconcile.lock().unwrap() = Some(Arc::new({
        let mux = Arc::downgrade(mux);
        move |surface| {
            surface.fail_next_test_master_resize();
            if fail_exit_persistence {
                mux.upgrade()
                    .unwrap()
                    .workspace_registry
                    .lock()
                    .unwrap()
                    .set_terminal_exit_failure(true)
                    .unwrap();
            }
        }
    }));
    let workspace =
        mux.create_empty_workspace(Some("cell-pixel-failure".into()), None, None).unwrap();
    let terminal_id = TerminalId::random().unwrap();
    let terminal_hex = terminal_id.to_hex();
    let reservation = TerminalReservationRequest {
        terminal_id,
        mutation: WorkspaceMutation::daemon("cell-pixel-failure", "test").unwrap(),
        fingerprint: serde_json::json!({"test":"cell-pixel-failure"}),
        expected_generation: None,
        expected_revision: None,
        on_exit: TerminalOnExit::Close,
        tab_id: None,
        env: Vec::new(),
    };
    let result = mux.spawn_surface_in_workspace_reserved(
        &workspace.key,
        None,
        Some((80, 24)),
        None,
        reservation,
    );
    (terminal_hex, result)
}

#[test]
fn terminal_spawn_cell_pixel_failure_uses_stable_exit_reason() {
    let mux = test_mux();
    let (terminal_id, result) = spawn_terminal_with_cell_pixel_failure(&mux, false);

    let error = result.expect_err("injected cell-pixel failure must abort terminal creation");
    assert!(format!("{error:#}").contains("injected PTY master resize failure"));
    let exited = mux
        .workspace_registry
        .lock()
        .unwrap()
        .terminal_record(&terminal_id)
        .unwrap()
        .unwrap()
        .exit
        .unwrap();
    assert_eq!(
        exited["outcome"],
        serde_json::json!({
            "kind":"unknown",
            "reason":"cell-pixel-reconcile-failed",
        })
    );
    assert!(!exited.to_string().contains("injected PTY master resize failure"));
}

#[test]
fn terminal_spawn_cell_pixel_failure_propagates_exit_persistence_error() {
    let mux = test_mux();
    let (_, result) = spawn_terminal_with_cell_pixel_failure(&mux, true);

    let error = result.expect_err("injected persistence failure must abort terminal creation");
    assert!(
        format!("{error:#}")
            .contains("could not persist terminal exit after cell-pixel reconciliation failed"),
        "unexpected terminal creation error: {error:#}"
    );
}

/// A terminal create holds its workspace lifecycle and then takes the
/// cell-pixel lifecycle for the creation size. A failed browser target
/// adoption closes its tab under that workspace lifecycle, so it must not
/// still hold the cell-pixel lifecycle there: the two would wait on each
/// other for good.
#[test]
fn failed_browser_target_adoption_rolls_back_without_the_cell_pixel_lifecycle() {
    let mux = test_mux();
    let opener = mux.new_browser_tab("about:blank#opener".into(), None, Some((80, 24))).unwrap();
    let workspace = mux.surface_workspace(opener.id).unwrap();
    let tabs_before =
        mux.with_state(|state| state.panes[&state.pane_of(opener.id).unwrap()].tabs.len());
    let creation_could_lock = Arc::new(Mutex::new(None));
    *mux.browser_adopt_before_rollback.lock().unwrap() = Some(Arc::new({
        let mux = Arc::downgrade(&mux);
        let creation_could_lock = creation_could_lock.clone();
        move || {
            let mux = mux.upgrade().unwrap();
            // The order of a terminal create in this workspace, on its own thread.
            let could_lock = std::thread::scope(|scope| {
                scope
                    .spawn(|| {
                        let lifecycle = mux.workspace_lifecycle(workspace);
                        let _workspace_lifecycle = lifecycle.lock().unwrap();
                        mux.cell_pixel_lifecycle.try_lock().is_ok()
                    })
                    .join()
                    .unwrap()
            });
            *creation_could_lock.lock().unwrap() = Some(could_lock);
        }
    }));
    mux.set_resource_patch_failure_for_test(true);

    let error = mux.adopt_browser_target_tab(opener.id, "about:blank#adopted".into()).unwrap_err();

    mux.set_resource_patch_failure_for_test(false);
    *mux.browser_adopt_before_rollback.lock().unwrap() = None;
    assert!(
        format!("{error:#}").contains("could not persist adopted browser target"),
        "unexpected error: {error:#}"
    );
    assert_eq!(
        *creation_could_lock.lock().unwrap(),
        Some(true),
        "the adoption rollback held the cell-pixel lifecycle while it waited for the workspace \
         lifecycle that a terminal create holds before it takes the cell-pixel lifecycle"
    );
    let tabs_after =
        mux.with_state(|state| state.panes[&state.pane_of(opener.id).unwrap()].tabs.len());
    assert_eq!(tabs_after, tabs_before, "the rollback did not close the adopted tab");
    opener.kill();
}
