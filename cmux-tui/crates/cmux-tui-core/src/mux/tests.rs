//! Unit tests for the `Mux` coordinator. Topic suites live in `mux/tests/`;
//! this module holds their shared fixtures.

use super::*;
use std::collections::HashMap;

#[cfg(unix)]
mod agent_activity;
mod agent_hook_fences;
mod agent_hook_retry;
#[cfg(unix)]
mod agent_hooks_at_rest;
#[cfg(unix)]
mod agent_hooks_at_rest_reopen;
#[cfg(unix)]
mod agent_plugin_refresh_at_rest;
mod agent_presence;
mod agent_records;
mod agent_reply_text;
mod agent_reports;
#[cfg(unix)]
mod agent_reports_at_rest;
mod agent_roster_catch_up;
mod agent_roster_fold_lock;
mod agent_roster_kind_scope;
mod agent_roster_poison;
mod agent_roster_restore;
mod agent_screen_exit;
mod agent_start_mark;
#[cfg(unix)]
mod agent_turn_end_commits;
#[cfg(unix)]
mod agent_turn_end_crash_order;
pub(crate) mod at_rest_writers;
mod cell_pixel_fanout;
mod cell_pixels;
mod checkpoint_retention;
mod column_update;
#[cfg(unix)]
mod create_after_discard;
#[cfg(unix)]
mod create_commit_cost;
mod create_entity_cost;
mod creation_burst;
mod deleted_bytes;
mod diagnostics;
mod disk_budget;
mod disk_usage_read_cost;
mod divider_visibility;
mod dock_columns;
mod exit_snapshot_cost;
pub(crate) mod floating_panes;
mod history_agent_fold;
#[cfg(unix)]
mod history_agent_save_stride;
#[cfg(unix)]
mod holder_late_start;
#[cfg(unix)]
mod idle_stop_fence;
#[cfg(all(target_os = "linux", target_env = "gnu"))]
mod idle_terminal_memory;
mod input_queue_backstop;
mod journal_lane_full;
mod journal_roster;
mod journal_seal_cost;
mod journal_vacuum_backlog;
mod kitty_budget;
mod kitty_reservation;
mod layout_apply_focus;
mod layout_race_fuzz;
mod layout_sizes;
#[cfg(unix)]
mod layout_sizes_session_cost;
mod layout_undo;
mod layout_undo_commit;
mod lone_dock;
mod matrix;
mod new_terminal_folder_delta;
mod notifications;
mod output_read_window;
mod pane_close;
mod project_observe_at_rest;
mod project_watch_burst;
mod read_paths;
mod registry_premigrate;
mod registry_reads;
mod resource_effects;
mod resource_restore;
mod resource_selectors;
mod respawn_gate_jump;
mod restart;
mod restart_session_lock;
mod rows;
mod scoped_load_side_tables;
mod session_lists;
mod signaled_mutex;
mod single_reads;
mod snapshot_read;
mod split_ratio;
mod stack_layout;
mod surface_notifications;
mod tab_identity;
mod tab_update_scoped;
mod tab_workspace_move;
mod tabs;
mod terminal_exit_restart;
mod terminal_live_cost;
mod terminal_moves;
mod terminal_publisher;
mod terminal_registry;
mod terminal_views;
mod unreadable_exit_sidecar;
mod view_close_replay;
mod viewport_columns;
mod window_record_put_cost;
#[cfg(unix)]
pub(crate) mod workspace_close_cost;
#[cfg(unix)]
mod workspace_close_time;
mod workspace_materialize;
#[cfg(unix)]
mod workspace_registry_stress;
mod workspaces;
mod writer_lock_order;

use crate::layout::{DEFAULT_VIEWPORT_PANE_WIDTH, VirtualRect};
use crate::resource::{MachinePublicId, SessionPublicId, TabPublicId};
use crate::workspace_registry::{
    RegistryPane, RegistryScreen, RegistryViewportColumn, ResourceChange, ResourcePatch,
};

fn test_mux() -> Arc<Mux> {
    Mux::new_for_test(
        agent_roster_fold::rebuild_faults::SHARED_TEST_SESSION,
        SurfaceOptions::default(),
    )
}

/// A test daemon with a session of its own: one a test injects roster faults into
/// (`rebuild_faults`, keyed by session name), so they reach no other test's daemon.
fn unique_test_mux(label: &str) -> Arc<Mux> {
    Mux::new_for_test(
        format!("{label}-{}", crate::workspace_registry::new_uuid_v4()),
        SurfaceOptions::default(),
    )
}

use super::test_fixtures::{
    open_persistent_test_mux, resource_restore_fixture, resource_restore_patch, restore_browser_id,
    restore_pane_id, restore_screen_id, restore_split_id, restore_tab_id, restore_terminal_id,
    restore_workspace_id,
};

/// Stops a test daemon the way the real one stops (`shutdown`, then the
/// owner frees the session, as `release_ownership` does), so a restart on
/// its session folder finds the session free even while a worker of the
/// stopped daemon still holds it (restart_session_lock.rs).
fn stop_test_daemon(mux: Arc<Mux>) {
    mux.shutdown();
    mux.release_session();
    drop(mux);
}

fn assert_terminal_view_detached(mux: &Mux, surface: SurfaceId) {
    assert!(!mux.with_state(|state| state.surfaces.contains_key(&surface)));
    assert!(mux.surface(surface).is_some(), "terminal runtime must remain catalog-owned");
}

fn wait_for_kitty_image_budget(mux: &Mux) {
    // The stress cases create every process-budget owner while the rest
    // of this 800-test binary is also scheduling worker threads. Wait on
    // the worker's state transition instead of polling CPU progress.
    assert!(
        mux.wait_for_kitty_image_budget_idle_for_test(
            crate::terminal_host_runtime::CONTROL_RESPONSE_TIMEOUT.saturating_mul(15),
        ),
        "Kitty image budget worker did not converge"
    );
}

fn close_terminal_runtime_for_test(mux: &Mux, surface: &Surface) {
    let identity =
        mux.resource_terminal_host_identity(surface).expect("test terminal has a host identity");
    mux.close_terminal(&identity.terminal_id, &identity.incarnation).unwrap();
}

fn public_request(
    mux: &Arc<Mux>,
    id: &str,
    operation: &str,
    params: Value,
    idempotency_key: Option<&str>,
) -> Value {
    let mut request = serde_json::json!({
        "protocol":"cmux.protocol/2",
        "type":"request",
        "id":id,
        "operation":operation,
        "params":params,
    });
    if let Some(idempotency_key) = idempotency_key {
        request["idempotency_key"] = Value::String(idempotency_key.to_string());
    }
    crate::resource_router::handle_resource_message(mux, &request.to_string()).unwrap()
}

fn state_topology_fingerprint(state: &State) -> String {
    let workspaces = state
        .workspaces
        .iter()
        .map(|workspace| {
            (
                workspace.id,
                workspace.public_id.clone(),
                workspace.key.clone(),
                workspace.name.clone(),
                workspace.active_screen,
                workspace
                    .screens
                    .iter()
                    .map(|screen| {
                        (
                            screen.id,
                            screen.public_id.clone(),
                            screen.layout_revision,
                            format!("{:?}", screen.layout_snapshot()),
                            format!("{:?}", screen.layout_undo),
                        )
                    })
                    .collect::<Vec<_>>(),
            )
        })
        .collect::<Vec<_>>();
    let mut panes = state
        .panes
        .iter()
        .map(|(id, pane)| (*id, pane.tabs.clone(), pane.active_tab))
        .collect::<Vec<_>>();
    panes.sort_by_key(|(id, _, _)| *id);
    let mut surfaces = state.surfaces.keys().copied().collect::<Vec<_>>();
    surfaces.sort_unstable();
    format!(
        "{:?}",
        (
            state.resource_revision,
            state.workspace_revision,
            state.active_workspace,
            workspaces,
            panes,
            surfaces,
        )
    )
}

#[cfg(unix)]
fn insert_running_terminal_identity_surface(
    mux: &Arc<Mux>,
    terminal_id: &str,
    incarnation: &str,
    workspace_key: &str,
) -> Arc<Surface> {
    let surface =
        mux.seed_running_terminal_for_test(terminal_id, incarnation, workspace_key).unwrap();
    mux.surface(surface).unwrap()
}

/// The public agent rows the hook projector wrote. Tests that drive
/// `apply_agent_hook_record` directly (to reorder or replay sequences)
/// bypass the journal append, so the journal-folded roster behind
/// `list_agents` never sees those events; the projector's fences and
/// its durable projection are what they exercise.
fn hook_projected_agents(mux: &Mux) -> Vec<Value> {
    crate::resource_api::public_session_snapshot(mux).unwrap()["agents"].as_array().unwrap().clone()
}

/// Append one hook event through the real journal ingress path, which
/// runs the hook projector (public agent rows) and the roster fold
/// (`list_agents`, the TUI and raw `agents`) exactly as a hook helper does.
fn append_journal_hook(
    mux: &Arc<Mux>,
    terminal_id: &TerminalPublicId,
    event: &str,
    session_id: Option<&str>,
) {
    let native = match session_id {
        Some(session_id) => serde_json::json!({ "session_id": session_id }),
        None => serde_json::json!({}),
    };
    let ingress = crate::agent_hooks::agent_hook_journal_ingress(
        "claude",
        event,
        Some(terminal_id.as_str()),
        native,
    )
    .unwrap();
    let key = format!("roster-fence-{}", crate::workspace_registry::new_uuid_v4());
    mux.append_journal_ingress(&ingress, "test", &key).unwrap();
}

/// `mux` once the agent roster's owner finished the work recorded so far. It
/// folds after the request that asked for it answered (`agent_roster_worker.rs`),
/// so a test reads the roster through this.
#[track_caller]
fn settled(mux: &Mux) -> &Mux {
    assert!(mux.settle_agent_roster_for_test(), "the agent roster's owner settles");
    mux
}

fn roster_agent_state(mux: &Mux, terminal_id: &TerminalPublicId) -> Option<String> {
    settled(mux)
        .agent_roster
        .lock()
        .unwrap()
        .roster
        .entries
        .get(terminal_id.as_str())
        .map(|entry| entry.state.clone())
}

fn seed_split_ratio_tree(mux: &Arc<Mux>) -> (PaneId, PaneId, PaneId, SplitId, SplitId) {
    let first = mux.new_workspace(None, None).unwrap();
    let p1 = mux.with_state(|state| state.pane_of(first.id).unwrap());
    let second = mux.split(p1, SplitDir::Right, None).unwrap();
    let p2 = mux.with_state(|state| state.pane_of(second.id).unwrap());
    let third = mux.split(p1, SplitDir::Right, None).unwrap();
    let p3 = mux.with_state(|state| state.pane_of(third.id).unwrap());
    let (root_split, inner_split) = mux.with_state(|state| {
        let Node::Split { id: root, a, .. } = &state.workspaces[0].screens[0].root else {
            panic!("root should be split");
        };
        let Node::Split { id: inner, .. } = a.as_ref() else {
            panic!("first child should be split");
        };
        (*root, *inner)
    });
    (p1, p2, p3, root_split, inner_split)
}

fn split_spec(dir: SplitDir, ratio: f32, a: LayoutSpec, b: LayoutSpec) -> LayoutSpec {
    LayoutSpec::Split { dir, ratio, a: Box::new(a), b: Box::new(b) }
}

#[cfg(unix)]
#[test]
fn live_authority_install_and_rotation_preserve_open_pty() {
    const MUX_GENERATION: &str = "0123456789abcdef0123456789abcdef";
    const AUTHORITY_ONE: &str = "live-authority-one-00000000000000000001";
    const AUTHORITY_TWO: &str = "live-authority-two-00000000000000000002";

    fn wait_for_text(surface: &Surface, needle: &str) {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let text = surface.with_terminal(|terminal| terminal.plain_text()).unwrap().unwrap();
            if text.contains(needle) {
                return;
            }
            assert!(Instant::now() < deadline, "PTY did not emit {needle:?}; output: {text:?}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    let mux = Mux::new_provider_managed_pending(
        "authority-pty-test",
        SurfaceOptions::default(),
        MUX_GENERATION,
    )
    .unwrap();
    let workspace = mux.create_empty_workspace(Some("pty".into()), None, None).unwrap();
    let (surface, _) = mux
        .create_terminal_surface_in_workspace(
            &Actor::Daemon,
            workspace.workspace,
            Some(vec![
                "sh".into(),
                "-c".into(),
                "while IFS= read -r line; do printf 'authority-test:%s\\n' \"$line\"; done".into(),
            ]),
            None,
            None,
            Some((80, 24)),
        )
        .unwrap();
    let process_id = surface.process_id();
    surface.write_bytes(b"before\n").unwrap();
    wait_for_text(&surface, "authority-test:before");

    mux.install_or_rotate_provider_workspace_authority(
        MUX_GENERATION,
        0,
        41,
        ProviderWorkspaceAuthority::new(AUTHORITY_ONE).unwrap(),
    )
    .unwrap();
    mux.install_or_rotate_provider_workspace_authority(
        MUX_GENERATION,
        41,
        42,
        ProviderWorkspaceAuthority::new(AUTHORITY_TWO).unwrap(),
    )
    .unwrap();

    surface.write_bytes(b"after\n").unwrap();
    wait_for_text(&surface, "authority-test:after");
    assert_eq!(surface.process_id(), process_id);
    assert!(!surface.is_dead());
    mux.shutdown();
}

mod authority_rotation_tests;

#[test]
fn initial_bootstrap_lock_serializes_concurrent_callers() {
    use std::sync::{Arc, Barrier, mpsc};
    use std::thread;

    let mux = Mux::new("bootstrap-lock-test", SurfaceOptions::default());
    let barrier = Arc::new(Barrier::new(2));
    let (event_tx, event_rx) = mpsc::sync_channel(0);
    let (release_tx, release_rx) = mpsc::sync_channel(0);
    thread::scope(|scope| {
        let first_barrier = barrier.clone();
        let first_mux = mux.clone();
        let first_event_tx = event_tx.clone();
        scope.spawn(move || {
            let _guard = first_mux.lock_initial_bootstrap();
            first_event_tx.send(()).unwrap();
            first_barrier.wait();
            release_rx.recv().unwrap();
        });

        let second_barrier = barrier.clone();
        let second_mux = mux.clone();
        scope.spawn(move || {
            second_barrier.wait();
            let _guard = second_mux.lock_initial_bootstrap();
            event_tx.send(()).unwrap();
        });

        // The first caller holds the lock while the second caller attempts to
        // acquire it. The second event must therefore remain blocked until
        // the first caller is released.
        event_rx.recv().unwrap();
        assert!(event_rx.try_recv().is_err());
        release_tx.send(()).unwrap();
        event_rx.recv().unwrap();
    });
}
