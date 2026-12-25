//! A detached terminal adopted after its daemon died before the resource row committed: its public
//! id is saved before anyone can read it as running. No test here waits on a clock.

use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::mpsc;

use super::*;
use crate::mux::test_hooks::set_committed_before_route_publish_hook;
use crate::terminal_host_runtime::input_ack_surface_fixture;

const TERMINAL: &str = "00000000000040008000000000408270";
const INCARNATION: &str = "10000000000040008000000000408270";

struct TempRoot(PathBuf);

impl TempRoot {
    fn new() -> Self {
        let name = format!("cmux-detached-adoption-{}", crate::workspace_registry::new_uuid_v4());
        Self(std::env::temp_dir().join(name))
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A daemon that starts with a detached terminal row, adopting and with no resource row.
fn daemon_after_the_crash(root: &Path) -> Arc<Mux> {
    let mux =
        Mux::open_persistent("detached-adoption-id", SurfaceOptions::default(), root).unwrap();
    mux.seed_launching_terminal_for_test(TERMINAL, DETACHED_TERMINAL_WORKSPACE_KEY).unwrap();
    mux.commit_terminal_lifecycle_for_test(TERMINAL, TerminalLifecycle::Adopting, INCARNATION)
        .unwrap();
    assert_eq!(mux.terminal_public_id_for_host(TERMINAL).unwrap(), None, "setup: no saved id");
    mux
}

/// One try of the adoption, on a connection to a fake host.
fn adopt(mux: &Arc<Mux>) -> (anyhow::Result<()>, Arc<Surface>, UnixStream) {
    let binding = mux.restored_terminal_binding(TERMINAL).unwrap().expect("a detached binding");
    assert!(binding.placements.is_empty(), "a detached terminal has no tab");
    let (mut attachment, host) = input_ack_surface_fixture();
    attachment.record.terminal_id = TERMINAL.into();
    attachment.record.incarnation = INCARNATION.into();
    attachment.record.workspace_key = DETACHED_TERMINAL_WORKSPACE_KEY.into();
    let surface = Surface::spawn_hosted_adopted_without_tab_for_test(
        mux.next_surface_id_for_test(),
        Arc::downgrade(mux),
        attachment,
        binding.public_id,
    )
    .unwrap();
    let adopted = mux.finish_terminal_adoption(TERMINAL, INCARNATION, surface.clone());
    (adopted, surface, host)
}

fn registry_file(folder: &Path) -> Option<PathBuf> {
    std::fs::read_dir(folder).ok()?.flatten().map(|entry| entry.path()).find_map(|path| {
        if path.is_dir() {
            return registry_file(&path);
        }
        path.file_name().is_some_and(|name| name == "workspace-registry.sqlite3").then_some(path)
    })
}

#[test]
fn cmux_next_an_adopted_detached_terminal_is_running_only_with_its_public_id() {
    let root = TempRoot::new();
    let mux = daemon_after_the_crash(&root.0);
    // Right after the commit that says running, a second connection reads what is durable then.
    let file = registry_file(&root.0).expect("the registry file");
    let (send, read) = mpsc::channel();
    set_committed_before_route_publish_hook(move || {
        let registry = rusqlite::Connection::open(file).unwrap();
        let saved: Option<String> = registry
            .query_row(
                "SELECT public_id FROM resource_terminals WHERE terminal_id = ?1",
                [TERMINAL],
                |row| row.get(0),
            )
            .ok();
        send.send(saved).unwrap();
    });
    let (adopted, surface, _host) = adopt(&mux);
    adopted.unwrap();

    let when_running = read.try_recv().expect("the adoption committed");
    let id = mux.terminal_public_id_for_host(TERMINAL).unwrap().expect("a saved id");
    assert_eq!(when_running.as_deref(), Some(id.as_str()), "running before its id was saved");
    assert_eq!(surface.terminal_public_id(), Some(&id));
    let resolved = mux.resolve_terminal(TERMINAL).unwrap().unwrap();
    assert_eq!(resolved.terminal.lifecycle, TerminalLifecycle::Running);
    assert!(resolved.surface.is_none(), "it has no tab");
}

/// The id is saved, then the adoption fails: the next try adopts under the same id.
#[test]
fn cmux_next_a_failed_detached_adoption_is_tried_again_under_the_same_public_id() {
    let root = TempRoot::new();
    let mux = daemon_after_the_crash(&root.0);
    mux.terminal_adoption_insert_failures.store(1, std::sync::atomic::Ordering::Release);
    let (failed, _first, _first_host) = adopt(&mux);
    failed.expect_err("the injected failure");
    let saved = mux.terminal_public_id_for_host(TERMINAL).unwrap().expect("a saved id");
    let resolved = mux.resolve_terminal(TERMINAL).unwrap().unwrap();
    assert_eq!(resolved.terminal.lifecycle, TerminalLifecycle::Adopting);

    let (adopted, second, _second_host) = adopt(&mux);
    adopted.unwrap();
    assert_eq!(second.terminal_public_id(), Some(&saved));
    assert_eq!(mux.terminal_public_id_for_host(TERMINAL).unwrap(), Some(saved));
}

/// The registry refuses the id (a full disk): the terminal runs all the same, and gets its id with
/// the next save that works.
#[test]
fn cmux_next_a_detached_terminal_whose_id_cannot_be_saved_is_adopted_all_the_same() {
    let root = TempRoot::new();
    let mux = daemon_after_the_crash(&root.0);
    let file = registry_file(&root.0).expect("the registry file");
    let registry = rusqlite::Connection::open(file).unwrap();
    registry
        .execute_batch(
            "CREATE TRIGGER no_room BEFORE INSERT ON resource_terminals
             BEGIN SELECT RAISE(ABORT, 'no room'); END;",
        )
        .unwrap();
    let (adopted, surface, _host) = adopt(&mux);
    adopted.expect("adopted without a saved id");
    let resolved = mux.resolve_terminal(TERMINAL).unwrap().unwrap();
    assert_eq!(resolved.terminal.lifecycle, TerminalLifecycle::Running);
    assert_eq!(mux.terminal_public_id_for_host(TERMINAL).unwrap(), None, "setup: nothing saved");
    let running = mux.detached_terminal_result(TERMINAL, false).unwrap();
    assert_eq!(running.created_surface, Some(surface.id), "the running shell can be reached");

    registry.execute_batch("DROP TRIGGER no_room;").unwrap();
    let next = serde_json::json!({"next": true});
    mux.commit_full_resource_projection_with_mutation(
        &WorkspaceMutation::daemon_local("detached-adoption-test"),
        "test.next_projection",
        &next,
        next.clone(),
    )
    .unwrap();
    let saved = mux.terminal_public_id_for_host(TERMINAL).unwrap();
    assert_eq!(saved.as_ref(), surface.terminal_public_id(), "the next projection saves it");
}

/// Only the first save fails: the second, right after "running", saves the id and tells clients.
#[test]
fn cmux_next_an_id_saved_late_is_announced() {
    let root = TempRoot::new();
    let mux = daemon_after_the_crash(&root.0);
    let file = registry_file(&root.0).expect("the registry file");
    rusqlite::Connection::open(&file)
        .unwrap()
        .execute_batch(
            "CREATE TRIGGER no_room BEFORE INSERT ON resource_terminals
             BEGIN SELECT RAISE(ABORT, 'no room'); END;",
        )
        .unwrap();
    let events = mux.subscribe();
    set_committed_before_route_publish_hook(move || {
        rusqlite::Connection::open(file).unwrap().execute_batch("DROP TRIGGER no_room;").unwrap();
    });
    let (adopted, surface, _host) = adopt(&mux);
    adopted.unwrap();
    let saved = mux.terminal_public_id_for_host(TERMINAL).unwrap();
    assert_eq!(saved.as_ref(), surface.terminal_public_id());
    let told = events
        .try_iter()
        .filter(|event| matches!(event, MuxEvent::TerminalRegistryChanged { .. }))
        .count();
    assert_eq!(told, 2, "once for running, once for the id");
}
