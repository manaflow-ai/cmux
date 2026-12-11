//! A restart on a test daemon's session folder right after its stop.
//!
//! A worker thread or job of the stopped daemon can still hold the daemon,
//! and its session's two locks with it, for a moment after `shutdown()`
//! returns. Under load (the 958-test agent set on rbx, 2026-12-03) five
//! restart tests opened the session in that moment and failed with
//! "workspace session is already owned by another daemon": two in
//! history_agent_save_stride, agent_session_id_survives_restart,
//! history_agent_fold's restart and registry_premigrate's partial kind map.
//! The real daemon frees the session itself after `shutdown()`
//! (`release_ownership`), whoever still holds it.

use super::*;

#[test]
fn a_restart_finds_the_session_free_while_a_worker_still_holds_the_stopped_daemon() {
    let root = std::env::temp_dir()
        .join(format!("cmux-restart-session-lock-{}", crate::workspace_registry::new_uuid_v4()));
    let session = "restart-session-lock";
    let mux = open_persistent_test_mux(session, &root);
    // A worker of the daemon that has not let it go yet.
    let worker = Arc::clone(&mux);
    stop_test_daemon(mux);
    let reopened = WorkspaceRegistry::open(&root, session).map(drop).map_err(|e| format!("{e:#}"));
    drop(worker);
    let _ = std::fs::remove_dir_all(&root);
    assert_eq!(reopened, Ok(()), "the restart found the session still owned");
}
