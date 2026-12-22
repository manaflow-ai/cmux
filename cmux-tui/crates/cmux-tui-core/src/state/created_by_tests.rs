//! `workspace.create {created_by}` (ask-48544d7525): under `afterCurrent` a
//! workspace an agent or a script makes goes next to the workspace that made
//! it, below it and its earlier children, in its group; with no creator,
//! first (never the end). Never next to the person's selection, and the
//! selection stays. Under `top` (the default) it goes first like any create. The creator is stored,
//! shown as `extra.created_by`, and kept across a restart.

use serde_json::json;

use super::tests::{Session, empty_workspace, mutate, read};
use crate::mux::*;
use crate::state::prelude::*;
use crate::user_settings::NewWorkspacePlacement;

fn listed(mux: &Arc<Mux>, ids: &[&str]) -> Vec<String> {
    read(mux, "workspace.list", json!({"order": "personal"}))
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|workspace| workspace["id"].as_str())
        .filter(|id| ids.contains(id))
        .map(str::to_string)
        .collect()
}

fn workspace(mux: &Arc<Mux>, id: &str) -> Value {
    read(mux, "workspace.list", json!({}))
        .as_array()
        .unwrap()
        .iter()
        .find(|workspace| workspace["id"] == id)
        .cloned()
        .unwrap()
}

fn created(mux: &Arc<Mux>, name: &str, created_by: Value) -> String {
    mutate(
        mux,
        "workspace.create",
        json!({"name": name, "initial_content": "empty", "created_by": created_by}),
        &format!("create-{name}"),
    )["workspace_id"]
        .as_str()
        .unwrap()
        .to_string()
}

fn focus(mux: &Arc<Mux>, id: &str) {
    mutate(mux, "workspace.focus", json!({"workspace": id}), &format!("focus-{id}"));
}

/// Leo has c selected while an agent in a makes workspaces: they go below a
/// (each after the earlier ones, a grandchild right below its own creator),
/// not below c, and c stays selected. A creator named by its key (what a
/// terminal's `CMUX_WORKSPACE_ID` holds) works the same.
#[test]
fn an_agent_workspace_goes_below_its_creator_not_the_selection() {
    let session = Session::new("created-by-beside");
    let mux = session.open();
    // a, b, c in that order whatever a create does to the selection.
    let bottom = NewWorkspacePlacement::Bottom.set_for_test();
    let a = empty_workspace(&mux, "a");
    let b = empty_workspace(&mux, "b");
    let c = empty_workspace(&mux, "c");
    drop(bottom);
    let _after = NewWorkspacePlacement::AfterCurrent.set_for_test();
    focus(&mux, &c);
    let x = created(&mux, "x", json!({"kind": "agent", "workspace": a, "session": "s-1"}));
    let y = created(&mux, "y", json!({"kind": "agent", "workspace": a}));
    let x_key = workspace(&mux, &x)["extra"]["key"].as_str().unwrap().to_string();
    // As a terminal's `CMUX_WORKSPACE_ID` may hold it: undashed, uppercase.
    let env_form = x_key.replace('-', "").to_uppercase();
    let z = created(&mux, "z", json!({"kind": "script", "workspace": env_form}));
    let ids = [&a, &b, &c, &x, &y, &z].map(String::as_str);
    let [a, b, c, x, y, z] = ids;
    assert_eq!(listed(&mux, &ids), [a, x, z, y, b, c].map(str::to_string).to_vec());
    assert_eq!(workspace(&mux, c)["focused"], true, "an agent create moved the selection");
    assert_eq!(
        workspace(&mux, x)["extra"]["created_by"],
        json!({"kind": "agent", "workspace": a, "session": "s-1"})
    );
    assert_eq!(
        workspace(&mux, z)["extra"]["created_by"],
        json!({"kind": "script", "workspace": x})
    );
    assert!(workspace(&mux, b)["extra"].get("created_by").is_none());
    // A person's create keeps the setting's place: below the selection.
    let p = created(&mux, "p", json!({"kind": "person"}));
    assert_eq!(listed(&mux, &[c, &p]), [c.to_string(), p.clone()]);
    drop(mux);
    let mux = session.open();
    assert_eq!(listed(&mux, &ids), [a, x, z, y, b, c].map(str::to_string).to_vec());
    assert_eq!(
        workspace(&mux, x)["extra"]["created_by"]["workspace"],
        a,
        "not kept across restart"
    );
    mux.shutdown();
}

/// A creator in a group: its children join the group, right below it.
#[test]
fn an_agent_workspace_joins_its_creators_group() {
    let _after = NewWorkspacePlacement::AfterCurrent.set_for_test();
    let session = Session::new("created-by-group");
    let mux = session.open();
    let a = empty_workspace(&mux, "a");
    let b = empty_workspace(&mux, "b");
    let loose = empty_workspace(&mux, "loose");
    let work = mutate(&mux, "workspace_group.create", json!({"name": "Work"}), "group-Work")["id"]
        .as_str()
        .unwrap()
        .to_string();
    mutate(&mux, "workspace.place", json!({"workspace": a, "group": work}), "a-in-work");
    mutate(&mux, "workspace.place", json!({"workspace": b, "group": work}), "b-in-work");
    focus(&mux, &loose);
    let x = created(&mux, "x", json!({"kind": "agent", "workspace": a}));
    let ids = [&a, &b, &x].map(String::as_str);
    let [a, b, x] = ids;
    assert_eq!(listed(&mux, &ids), [a, x, b].map(str::to_string).to_vec());
    let placements = read(&mux, "workspace.placement.list", json!({}));
    let group_of = placements
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["workspace"]["workspace_id"] == x)
        .map(|row| row["group_id"].clone())
        .unwrap();
    assert_eq!(group_of, json!(work));
    assert_eq!(workspace(&mux, &loose)["focused"], true);
    mux.shutdown();
}

/// A workspace with a terminal (what a plain `cmux workspace create` makes)
/// commits through the effect journal, possibly on its writer thread: it
/// still goes below its creator and keeps `extra.created_by`.
#[test]
fn an_agent_terminal_workspace_goes_below_its_creator() {
    let session = Session::new("created-by-terminal");
    let mux = session.open();
    let bottom = NewWorkspacePlacement::Bottom.set_for_test();
    let a = empty_workspace(&mux, "a");
    let b = empty_workspace(&mux, "b");
    drop(bottom);
    let _after = NewWorkspacePlacement::AfterCurrent.set_for_test();
    focus(&mux, &b);
    let x = mutate(
        &mux,
        "workspace.create",
        json!({"name": "x", "initial_content": "terminal",
            "created_by": {"kind": "script", "workspace": a}}),
        "create-x",
    )["workspace_id"]
        .as_str()
        .unwrap()
        .to_string();
    let ids = [&a, &b, &x].map(String::as_str);
    let [a, b, x] = ids;
    assert_eq!(listed(&mux, &ids), [a, x, b].map(str::to_string).to_vec());
    assert_eq!(
        workspace(&mux, x)["extra"]["created_by"],
        json!({"kind": "script", "workspace": a})
    );
    mux.shutdown();
}

/// An agent or script create with no creator workspace (none named, or one
/// that is gone) goes first, never below the selection and never the end.
#[test]
fn an_agent_workspace_with_no_creator_goes_first() {
    let _after = NewWorkspacePlacement::AfterCurrent.set_for_test();
    let session = Session::new("created-by-none");
    let mux = session.open();
    let a = empty_workspace(&mux, "a");
    let b = empty_workspace(&mux, "b");
    focus(&mux, &a);
    let x = created(&mux, "x", json!({"kind": "agent", "session": "s-2"}));
    let y = created(&mux, "y", json!({"kind": "script", "workspace": "no-such-workspace"}));
    let ids = [&a, &b, &x, &y].map(String::as_str);
    let [a, b, x, y] = ids;
    assert_eq!(listed(&mux, &ids), [y, x, a, b].map(str::to_string).to_vec());
    assert_eq!(workspace(&mux, a)["focused"], true);
    assert_eq!(
        workspace(&mux, x)["extra"]["created_by"],
        json!({"kind": "agent", "session": "s-2"})
    );
    mux.shutdown();
}

/// An unknown kind is refused.
#[test]
fn created_by_needs_a_known_kind() {
    let session = Session::new("created-by-kind");
    let mux = session.open();
    let refused = super::tests::send(
        &mux,
        "workspace.create",
        json!({"initial_content": "empty", "created_by": {"kind": "robot"}}),
        Some("bad-kind"),
    );
    assert_eq!(super::tests::error_code(refused), "validation.invalid");
    mux.shutdown();
}

/// `created-by-detail-v1` (Leo, 2026-11-19: "acpmux should expose these a lot better"): an agent's
/// workspace, space and tab keep its session's name, host and purpose, shown with each, kept across
/// a restart; a person's create shows nothing new.
#[test]
fn an_agent_names_its_session_host_and_purpose_on_what_it_makes() {
    let session = Session::new("created-by-detail");
    let mux = session.open();
    let by = json!({"kind": "agent", "session": "s-7", "session_name": "desktop-helper",
                    "host": "studio-mac", "purpose": "Demo project for the weather widget"});
    let made = created(&mux, "tiny weather", by.clone());
    let mine = empty_workspace(&mux, "mine");
    let room = mutate(&mux, "room.create", json!({"name": "Space 2", "created_by": by}), "room-2")
        ["id"]
        .as_str()
        .unwrap()
        .to_string();
    let tab = mutate(
        &mux,
        "tab.create_terminal",
        json!({"workspace": mine, "created_by": {"kind": "agent", "session": "s-7",
               "purpose": "flow check"}}),
        "tab-agent",
    )["tab_id"]
        .as_str()
        .unwrap()
        .to_string();
    let check = |mux: &Arc<Mux>| {
        assert_eq!(workspace(mux, &made)["extra"]["created_by"], by);
        assert!(workspace(mux, &mine)["extra"].get("created_by").is_none(), "a person's create");
        let rooms = read(mux, "room.list", json!({}));
        let shown = rooms.as_array().unwrap().iter().find(|r| r["id"] == room).unwrap();
        assert_eq!(shown["created_by"]["session_name"], "desktop-helper");
        assert!(
            rooms
                .as_array()
                .unwrap()
                .iter()
                .filter(|r| r["id"] != room)
                .all(|r| r.get("created_by").is_none()),
            "the default space names no creator"
        );
        let tabs = read(mux, "tab.list", json!({}));
        let tabs = tabs.as_array().unwrap();
        let shown = tabs.iter().find(|t| t["id"] == tab).unwrap();
        assert_eq!(
            shown["extra"]["created_by"],
            json!({"kind": "agent", "session": "s-7", "purpose": "flow check"})
        );
        assert!(
            tabs.iter().filter(|t| t["id"] != tab).all(|t| t["extra"].get("created_by").is_none())
        );
        let scoped = read(mux, "tab.list", json!({"workspace": mine}));
        let scoped = scoped.as_array().unwrap().iter().find(|t| t["id"] == tab).unwrap().clone();
        assert_eq!(scoped["extra"]["created_by"]["purpose"], "flow check");
    };
    check(&mux);
    mux.shutdown();
    drop(mux);
    let mux = session.open();
    check(&mux);
    mutate(&mux, "room.delete", json!({"room": room}), "room-2-delete");
    mux.shutdown();
}

#[test]
fn a_chief_spawn_creates_in_the_background_even_inside_a_group() {
    use crate::workspace_registry::WorkspaceMutation;
    for placement in [NewWorkspacePlacement::Top, NewWorkspacePlacement::AfterCurrent] {
        let _placement = placement.set_for_test();
        let session = Session::new("background-chief");
        let mux = session.open();
        let person = empty_workspace(&mux, "person");
        let group = mutate(&mux, "workspace_group.create", json!({"name":"Private"}), "group");
        mutate(
            &mux,
            "workspace.place",
            json!({"workspace": person, "group": group["id"]}),
            "place",
        );
        focus(&mux, &person);

        let operation = WorkspaceMutation::daemon_local("optchat-chief");
        let create = || {
            mux.create_empty_workspace_with_mutation(
                Some("subagent".into()),
                None,
                None,
                None,
                &operation,
                false,
            )
            .unwrap()
        };
        let first = create();
        let rows = read(&mux, "workspace.list", json!({}));
        let id =
            rows.as_array().unwrap().iter().find(|row| row["name"] == "subagent").unwrap()["id"]
                .as_str()
                .unwrap();
        assert_eq!(workspace(&mux, &person)["focused"], true);
        let order = read(&mux, "workspace.placement.list", json!({}));
        let row = order
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["workspace"]["workspace_id"] == id)
            .unwrap();
        assert!(row["group_id"].is_null(), "inherited a private group: {row}");
        assert_eq!(workspace(&mux, id)["extra"]["created_by"]["kind"], "agent");
        let replay = create();
        assert!(replay.replayed);
        assert_eq!(replay.workspace, first.workspace);
        assert_eq!(workspace(&mux, &person)["focused"], true);

        // A normal raw create is still the person's foreground action.
        mux.create_empty_workspace(Some("mine".into()), None, None).unwrap();
        assert_eq!(workspace(&mux, &person)["focused"], false);
        mux.shutdown();
    }
}
