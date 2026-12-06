//! Tests moved out of `cmux-tui-core` in RFD 0174 Step 5c because they compare against the
//! server's live advertised capability list and session socket bind.

use std::path::PathBuf;

use cmux_tui_core::workspace_registry::{WorkspaceRegistry, new_uuid_v4};
use serde_json::json;

struct RemoveOnDrop(PathBuf);

impl Drop for RemoveOnDrop {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_root(label: &str) -> PathBuf {
    std::env::temp_dir().join(format!("cmux-session-record-{label}-{}", new_uuid_v4()))
}

#[test]
fn every_capability_a_daemon_advertises_is_recorded() {
    let mut registry = WorkspaceRegistry::in_memory("session-record-advertised").unwrap();
    let transport = json!({"kind":"ssh","host":"build-box"});
    let mut names: Vec<&str> = super::static_capabilities();
    names.extend(
        super::agent_session_attach::ENDPOINT_HARNESS_CAPABILITIES
            .iter()
            .map(|(_, capability)| *capability),
    );
    let capabilities = json!(names);
    let (record, _) = registry
        .put_session("cloud-1", None, None, &transport, Some(&capabilities), None)
        .expect("a daemon's own advertised list is recorded");
    assert_eq!(record.capabilities.as_ref(), Some(&capabilities));
}

#[test]
fn cloud_machines_save_and_restore_across_an_update_handoff() {
    let mut names: Vec<&str> = super::static_capabilities();
    names.extend(
        super::agent_session_attach::ENDPOINT_HARNESS_CAPABILITIES
            .iter()
            .map(|(_, capability)| *capability),
    );
    names.sort_unstable();
    assert!(names.iter().any(|name| name.contains(':')), "the list carries a ':' token");
    let capabilities = json!(names);
    let machines = [("cloud-auto-demo", "auto-demo"), ("cloud-chats-7", "cloud-chats-7")];
    let transport = |machine: &str| json!({"kind":"cloud","machine": machine});
    let root = temp_root("update-handoff");
    let _cleanup = RemoveOnDrop(root.clone());

    {
        let mut registry = WorkspaceRegistry::open(&root, "session-record").unwrap();
        for (session, name) in machines {
            let (record, created) = registry
                .put_session(
                    session,
                    Some(name),
                    None,
                    &transport(session),
                    Some(&capabilities),
                    None,
                )
                .unwrap_or_else(|error| panic!("{name} was not saved for restore: {error}"));
            assert!(created);
            assert_eq!(record.capabilities.as_ref(), Some(&capabilities));
        }
    }

    let mut registry = WorkspaceRegistry::open(&root, "session-record").unwrap();
    let session_put_rows = |reg: &WorkspaceRegistry| -> i64 {
        reg.connection
            .get()
            .query_row(
                "SELECT COUNT(*) FROM session_journal WHERE kind = 'personal.session.put'",
                [],
                |row| row.get(0),
            )
            .unwrap()
    };
    let rows_before_resend = session_put_rows(&registry);
    let sessions =
        cmux_tui_core::workspace_registry::personal_store::read_sessions(&registry.connection.get())
            .unwrap();
    for (session, name) in machines {
        let restored = sessions
            .iter()
            .find(|record| record.session_id == session)
            .unwrap_or_else(|| panic!("{name} restores after the handoff"));
        assert_eq!(restored.machine_name.as_deref(), Some(name));
        assert_eq!(restored.transport, transport(session));
        assert_eq!(restored.capabilities.as_ref(), Some(&capabilities));
    }

    for (session, name) in machines {
        let (record, created) = registry
            .put_session(session, Some(name), None, &transport(session), Some(&capabilities), None)
            .unwrap_or_else(|error| panic!("{name} resend after the handoff refused: {error}"));
        assert!(!created);
        assert_eq!(record.capabilities.as_ref(), Some(&capabilities));
    }
    assert_eq!(
        session_put_rows(&registry),
        rows_before_resend,
        "re-sending unchanged session records after handoff must not append journal rows"
    );
}

#[test]
fn cloud_repo_runtime_uses_actual_bound_custom_daemon_socket() {
    let id = new_uuid_v4();
    let session = format!("repo-{id}");
    let root = std::env::temp_dir().join(format!("cmux-repo-{}", &id[..12]));
    std::fs::create_dir_all(&root).unwrap();
    let _cleanup = RemoveOnDrop(root.clone());
    let mux = cmux_tui_core::Mux::new(&session, cmux_tui_core::SurfaceOptions::default());
    let path = root.join("custom-daemon.sock");
    let pending = super::bind_session_socket(&session, Some(path.clone()))
        .expect("bind session socket")
        .serve_restoring()
        .expect("serve restoring");
    let _guard = pending.attach(mux.clone());
    let runtime = cmux_tui_core::cloud_repos::runtime::Runtime::new(&mux, root.join("home"));
    assert_eq!(runtime.seed_socket, path);
}
