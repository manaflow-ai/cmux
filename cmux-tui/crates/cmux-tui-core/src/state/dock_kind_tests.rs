//! `workspace-kind-dock-v1` (dock_kind.rs): a window's Dock panel workspace
//! has kind `dock` in every read and is in no list of workspaces. The cmux
//! iOS app listed the Mac's right Dock as a workspace named "Dock": the
//! daemon called it `normal`, and only the Mac's own window record knew.

use rusqlite::Connection;
use serde_json::json;

use super::tests::{empty_workspace, error_code, mutate, read, send, snapshot};
use crate::mux::*;
use crate::state::prelude::*;
use crate::surface::SurfaceOptions;

fn test_mux(name: &str) -> Arc<Mux> {
    Mux::new_for_test(name, SurfaceOptions::default())
}

fn key_of(mux: &Mux, id: &str) -> String {
    workspace(mux, id)["extra"]["key"].as_str().unwrap().to_string()
}

fn workspace(mux: &Mux, id: &str) -> Value {
    snapshot(mux)["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|workspace| workspace["id"] == id)
        .unwrap_or_else(|| panic!("workspace {id} is not in the session"))
        .clone()
}

/// The ids `workspace.list` answers (the CLI's and MCP's `workspace list`).
fn listed(mux: &Arc<Mux>) -> Vec<String> {
    read(mux, "workspace.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .map(|workspace| workspace["id"].as_str().unwrap().to_string())
        .collect()
}

/// The raw tree's `kind` of workspace `id` (what the phone and the Mac read).
fn raw_kind(mux: &Mux, id: &str) -> Value {
    let tree = crate::tree_wire::workspaces_json(
        &mux.with_state(|state| state.clone()),
        &mux.tree_decorations(),
    );
    tree["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|workspace| workspace["resource_id"] == id)
        .unwrap_or_else(|| panic!("workspace {id} is not in the raw tree"))["kind"]
        .clone()
}

fn assert_dock(mux: &Arc<Mux>, id: &str) {
    assert_eq!(workspace(mux, id)["extra"]["kind"], "dock", "workspace value of {id}");
    assert_eq!(raw_kind(mux, id), "dock", "raw tree kind of {id}");
    assert!(!listed(mux).contains(&id.to_string()), "workspace.list lists the Dock {id}");
}

fn assert_normal(mux: &Arc<Mux>, id: &str) {
    assert!(workspace(mux, id)["extra"].get("kind").is_none(), "workspace value of {id}");
    assert_eq!(raw_kind(mux, id), "normal", "raw tree kind of {id}");
    assert!(listed(mux).contains(&id.to_string()), "workspace.list leaves out {id}");
}

/// `workspace.create {kind: "dock"}` makes the Dock's workspace with its kind on both
/// creation paths, and the lists leave it out from its first read on.
#[test]
fn workspace_create_kind_dock_is_a_dock_in_every_read_and_in_no_list() {
    let mux = test_mux("dock-kind-create");
    let kept = empty_workspace(&mux, "kept");
    for content in ["empty", "terminal"] {
        let created = mutate(
            &mux,
            "workspace.create",
            json!({"name": "Dock", "initial_content": content, "kind": "dock"}),
            &format!("create-dock-{content}"),
        );
        let dock = created["workspace_id"].as_str().unwrap().to_string();
        assert_dock(&mux, &dock);
        // A retry under the same key replays the same Dock.
        let replay = send(
            &mux,
            "workspace.create",
            json!({"name": "Dock", "initial_content": content, "kind": "dock"}),
            Some(&format!("create-dock-{content}")),
        )
        .unwrap();
        assert_eq!(replay["replayed"], true);
        assert_eq!(replay["value"]["workspace_id"], dock.as_str());
        // `workspace.get` still reads it by id.
        let got = read(&mux, "workspace.get", json!({"workspace": dock}));
        assert_eq!(got["extra"]["kind"], "dock");
    }
    assert_normal(&mux, &kept);
    // `kind: "normal"` is a plain workspace.
    let plain = mutate(
        &mux,
        "workspace.create",
        json!({"name": "plain", "initial_content": "empty", "kind": "normal"}),
        "create-plain",
    );
    assert_normal(&mux, plain["workspace_id"].as_str().unwrap());
    mux.shutdown();
}

/// A Dock outlives a restart, so it is never ephemeral; a kind only the store writes
/// (home, app) is refused, and nothing is made.
#[test]
fn workspace_create_refuses_a_dock_that_is_ephemeral_and_other_kinds() {
    let mux = test_mux("dock-kind-refusals");
    let before = snapshot(&mux)["workspaces"].as_array().unwrap().len();
    for (fields, key) in [
        (json!({"initial_content": "empty", "kind": "dock", "ephemeral": true}), "ephemeral-empty"),
        (
            json!({"initial_content": "terminal", "kind": "dock", "ephemeral": true}),
            "ephemeral-terminal",
        ),
        (json!({"initial_content": "empty", "kind": "home"}), "home"),
        (json!({"initial_content": "empty", "kind": "app"}), "app"),
    ] {
        let refused = send(&mux, "workspace.create", fields.clone(), Some(key));
        assert_eq!(error_code(refused), "validation.invalid", "{fields}");
    }
    assert_eq!(snapshot(&mux)["workspaces"].as_array().unwrap().len(), before);
    mux.shutdown();
}

/// A Dock made before the kind: the Mac's window record names it as its Dock panel
/// (`docks[].sidebar_panel`), and that put or patch marks it, live. A workspace docked by
/// hand (no `sidebar_panel`) stays a normal, listed workspace. Nothing is closed.
#[test]
fn a_window_record_naming_a_dock_panel_marks_its_workspace_once() {
    let mux = test_mux("dock-kind-adopt");
    let put_dock = empty_workspace(&mux, "Dock");
    let patch_dock = empty_workspace(&mux, "Dock-2");
    let by_hand = empty_workspace(&mux, "by-hand");
    let stage = empty_workspace(&mux, "stage");
    let (put_key, patch_key, hand_key) =
        (key_of(&mux, &put_dock), key_of(&mux, &patch_dock), key_of(&mux, &by_hand));
    for id in [&put_dock, &patch_dock, &by_hand, &stage] {
        assert_normal(&mux, id);
    }
    let events = mux.subscribe();

    // A whole put (an app without patches), as the Mac's mirror writes the head.
    mutate(
        &mux,
        "window_record.put",
        json!({"install_id": "install_a", "window_id": "win_1", "record": {
            "id": "win_1", "open": true, "order": 0, "workspace_key": key_of(&mux, &stage),
            "docks": [
                {"edge": "right", "workspace_key": put_key, "sidebar_panel": true},
                {"edge": "left", "workspace_key": hand_key},
            ],
        }}),
        "put-1",
    );
    assert_dock(&mux, &put_dock);
    assert_normal(&mux, &by_hand);
    assert_normal(&mux, &patch_dock);
    let put_dock_id = mux
        .with_state(|state| state.workspaces[state.workspace_index_by_key(&put_key).unwrap()].id);
    assert!(
        std::iter::from_fn(|| events.try_recv().ok()).any(|event| matches!(
            event,
            MuxEvent::WorkspacePresentationChanged(id) if id == put_dock_id
        )),
        "clients hear that the Dock changed"
    );

    // A patch of another window's head.
    mutate(
        &mux,
        "window_record.put",
        json!({"install_id": "install_a", "window_id": "win_2", "patch": {"set": {
            "id": "win_2", "open": true, "order": 1,
            "docks": [{"edge": "right", "workspace_key": patch_key, "sidebar_panel": true}],
        }}}),
        "patch-1",
    );
    assert_dock(&mux, &patch_dock);

    // The kind stays when the window lets the Dock go, and after a restart of the reads.
    mutate(
        &mux,
        "window_record.put",
        json!({"install_id": "install_a", "window_id": "win_1", "record": {
            "id": "win_1", "open": true, "order": 0, "workspace_key": key_of(&mux, &stage),
        }}),
        "put-2",
    );
    assert_dock(&mux, &put_dock);
    let reloaded = mux.workspace_registry.lock().unwrap().presentation_snapshot().unwrap();
    assert!(reloaded.dock_workspaces.contains(&put_key));
    assert!(reloaded.dock_workspaces.contains(&patch_key));
    assert!(!reloaded.dock_workspaces.contains(&hand_key));
    // Every workspace is still there: marking closes nothing.
    assert_eq!(snapshot(&mux)["workspaces"].as_array().unwrap().len(), 4);
    mux.shutdown();
}

/// An older store's kind table allows `home` and `app` only (and before that `home`
/// only); it is rebuilt once with `dock`, and every row keeps its fields.
#[test]
fn the_kind_table_of_an_older_store_takes_the_dock_kind() {
    for (table, rows) in [
        (
            "CREATE TABLE workspace_kind (
               workspace_id TEXT PRIMARY KEY NOT NULL,
               kind TEXT NOT NULL CHECK(kind IN ('home', 'app')),
               app_id TEXT,
               workspace_key TEXT,
               CHECK((kind = 'app') = (app_id IS NOT NULL))
             );
             CREATE UNIQUE INDEX workspace_kind_one_home ON workspace_kind(kind) WHERE kind = 'home';
             CREATE UNIQUE INDEX workspace_kind_one_app ON workspace_kind(app_id) WHERE kind = 'app';
             INSERT INTO workspace_kind VALUES('ws_home', 'home', NULL, NULL);
             INSERT INTO workspace_kind VALUES('ws_app', 'app', 'notes', 'key-app');",
            vec![
                ("ws_app".to_string(), "app".to_string(), Some("notes".to_string())),
                ("ws_home".to_string(), "home".to_string(), None),
            ],
        ),
        (
            "CREATE TABLE workspace_kind (
               workspace_id TEXT PRIMARY KEY NOT NULL,
               kind TEXT NOT NULL CHECK(kind = 'home')
             );
             CREATE UNIQUE INDEX workspace_kind_one_home ON workspace_kind(kind);
             INSERT INTO workspace_kind VALUES('ws_home', 'home');",
            vec![("ws_home".to_string(), "home".to_string(), None)],
        ),
    ] {
        let connection = Connection::open_in_memory().unwrap();
        connection.execute_batch(table).unwrap();
        let transaction = connection.unchecked_transaction().unwrap();
        crate::state::home_store::create_home_schema(&transaction).unwrap();
        // Twice: the rebuild runs once.
        crate::state::home_store::create_home_schema(&transaction).unwrap();
        assert!(
            crate::state::home_store::mark_workspace_dock(&transaction, "ws_dock", "key-dock")
                .unwrap()
        );
        // A workspace with a kind keeps it.
        assert!(
            !crate::state::home_store::mark_workspace_dock(&transaction, "ws_home", "key-home")
                .unwrap()
        );
        transaction.commit().unwrap();
        let mut statement = connection
            .prepare("SELECT workspace_id, kind, app_id FROM workspace_kind ORDER BY workspace_id")
            .unwrap();
        let read: Vec<(String, String, Option<String>)> = statement
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        let mut expected = rows;
        expected.push(("ws_dock".to_string(), "dock".to_string(), None));
        expected.sort();
        assert_eq!(read, expected);
        // The one-home index is back.
        assert!(
            connection
                .execute("INSERT INTO workspace_kind(workspace_id, kind) VALUES('ws_h2', 'home')", [])
                .is_err()
        );
    }
}
