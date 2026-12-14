//! Wire tests for the home session's personal state (`profiles-v1`,
//! plans/cmux-next/data-model.md section 3).

use super::*;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

fn run(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let writer = MessageWriter::new(QueuedSink {
        outbound: Arc::new(BoundedOutbound::default()),
        control: None,
    });
    let command: Command = serde_json::from_value(request)?;
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

fn personal_mux() -> Arc<Mux> {
    Mux::new_for_test("personal", crate::SurfaceOptions::default())
}

fn revision(mux: &Arc<Mux>) -> u64 {
    run(mux, json!({"cmd":"list-personal"})).unwrap()["personal_revision"].as_u64().unwrap()
}

#[test]
fn personal_state_starts_with_the_default_room_following_this_session() {
    let mux = personal_mux();
    let identity = run(&mux, json!({"cmd":"identify"})).unwrap();
    assert!(
        identity["capabilities"].as_array().unwrap().iter().any(|value| value == "profiles-v1")
    );
    let own = identity["registry_id"].as_str().unwrap().to_string();
    let personal = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(personal["profiles"][0]["id"], "default");
    assert_eq!(personal["profiles"][0]["index"], 0);
    assert_eq!(personal["profiles"][0]["follows"], json!([own]));
    let session = &personal["sessions"][0];
    assert_eq!(session["session_id"], json!(own));
    assert_eq!(session["transport"], json!({"kind":"local"}));
    assert_eq!(session["migrated"], true);
    assert_eq!(personal["pins"], json!([]));
}

#[test]
fn rooms_round_trip_over_the_wire() {
    let mux = personal_mux();
    let events = mux.subscribe();
    let created = run(
        &mux,
        json!({"cmd":"create-profile","profile":"prof_work","name":"Work","color":"green","icon":"🧪",
               "theme":"Catppuccin Mocha","defaults":{"cwd":"/tmp","env":{"A":"1"}}}),
    )
    .unwrap();
    assert_eq!(created["changed"], true);
    assert_eq!(created["profile"]["id"], "prof_work");
    assert_eq!(created["profile"]["index"], 1);
    assert_eq!(created["profile"]["defaults"]["env"]["A"], "1");
    assert!(created["profile"]["browser_profile_id"].is_null());
    let revision_after_create = revision(&mux);
    assert!(events.try_iter().any(|event| matches!(
        event,
        MuxEvent::PersonalChanged { personal_revision } if personal_revision == revision_after_create
    )));
    // A retry with the same id and name changes nothing.
    let retried =
        run(&mux, json!({"cmd":"create-profile","profile":"prof_work","name":"Work"})).unwrap();
    assert_eq!(retried["changed"], false);
    assert_eq!(revision(&mux), revision_after_create);
    // Absent fields stay, null clears.
    let updated =
        run(&mux, json!({"cmd":"update-profile","profile":"prof_work","theme":null,"icon":"👩‍💻"}))
            .unwrap();
    assert!(updated["profile"]["theme"].is_null());
    assert_eq!(updated["profile"]["color"], "green");
    assert_eq!(updated["profile"]["icon"], "👩‍💻");
    for bad in [
        json!({"cmd":"update-profile","profile":"prof_work","icon":"🧪🧪"}),
        json!({"cmd":"update-profile","profile":"prof_work","theme":"bad\u{7}"}),
        json!({"cmd":"update-profile","profile":"prof_work","browser_profile_id":"Not-A-Uuid"}),
        json!({"cmd":"create-profile","name":"Bad","color":"not a color"}),
        json!({"cmd":"delete-profile","profile":"default"}),
    ] {
        assert!(run(&mux, bad.clone()).is_err(), "{bad} must fail");
    }
    let flag =
        run(&mux, json!({"cmd":"update-profile","profile":"prof_work","icon":"🇯🇵"})).unwrap();
    assert_eq!(flag["profile"]["icon"], "🇯🇵");
    let moved = run(&mux, json!({"cmd":"move-profile","profile":"prof_work","index":0})).unwrap();
    assert_eq!(moved["profile"]["index"], 0);
    assert_eq!(moved["changed"], true);
    let follows = run(
        &mux,
        json!({"cmd":"set-profile-follows","profile":"prof_work","session_ids":["remote-1"]}),
    )
    .unwrap();
    assert_eq!(follows["profile"]["follows"], json!(["remote-1"]));
}

#[test]
fn pins_groups_and_room_deletion() {
    let mux = personal_mux();
    run(&mux, json!({"cmd":"create-profile","profile":"prof_work","name":"Work"})).unwrap();
    // A key that exists on no session yet can be pinned.
    let pinned = run(
        &mux,
        json!({"cmd":"pin-workspace","session_id":"remote-1","workspace_key":"future-key","profile":"prof_work"}),
    )
    .unwrap();
    assert_eq!(pinned["changed"], true);
    let again = run(
        &mux,
        json!({"cmd":"pin-workspace","session_id":"remote-1","workspace_key":"future-key","profile":"prof_work"}),
    )
    .unwrap();
    assert_eq!(again["changed"], false);
    // set-personal-workspace creates the row, appended last.
    let row = run(
        &mux,
        json!({"cmd":"set-personal-workspace","session_id":"remote-1","workspace_key":"future-key","theme":"Nord"}),
    )
    .unwrap();
    let count =
        run(&mux, json!({"cmd":"list-personal"})).unwrap()["workspaces"].as_array().unwrap().len();
    assert_eq!(row["workspace"]["index"], count - 1);
    assert_eq!(row["workspace"]["theme"], "Nord");
    let group = run(
        &mux,
        json!({"cmd":"create-personal-group","group":"grp_a","name":"Agents","profile":"prof_work"}),
    )
    .unwrap();
    assert_eq!(group["group"]["profile"], "prof_work");
    run(
        &mux,
        json!({"cmd":"set-personal-workspace","session_id":"remote-1","workspace_key":"future-key","group":"grp_a","index":0}),
    )
    .unwrap();
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(listed["workspaces"][0]["workspace_key"], "future-key");
    assert_eq!(listed["workspaces"][0]["group"], "grp_a");
    // Pinning to another room clears a group of the old room.
    run(
        &mux,
        json!({"cmd":"pin-workspace","session_id":"remote-1","workspace_key":"future-key","profile":"default"}),
    )
    .unwrap();
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert!(listed["workspaces"][0]["group"].is_null());
    // Moving a group to a room pins its members there.
    run(
        &mux,
        json!({"cmd":"set-personal-workspace","session_id":"remote-1","workspace_key":"future-key","group":"grp_a"}),
    )
    .unwrap();
    run(&mux, json!({"cmd":"update-personal-group","group":"grp_a","profile":"default"})).unwrap();
    run(&mux, json!({"cmd":"update-personal-group","group":"grp_a","profile":"prof_work"}))
        .unwrap();
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(
        listed["pins"],
        json!([{"session_id":"remote-1","workspace_key":"future-key","profile":"prof_work"}])
    );
    // Delete without a target: pins removed, groups deleted, members ungrouped.
    let deleted = run(&mux, json!({"cmd":"delete-profile","profile":"prof_work"})).unwrap();
    assert!(deleted["moved_to"].is_null());
    // Delete Space is one reopenable closed group (SPACE-DELETE-CLOSES-ITS-WORKSPACES).
    assert!(deleted["closed_id"].as_str().is_some_and(|id| id.starts_with("closed_")));
    assert_eq!(
        deleted["unpinned"],
        json!([{"session_id":"remote-1","workspace_key":"future-key"}])
    );
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(listed["profiles"].as_array().unwrap().len(), 1);
    assert_eq!(listed["groups"], json!([]));
    assert!(listed["workspaces"][0]["group"].is_null());
    // Delete with a target moves pins and groups.
    run(&mux, json!({"cmd":"create-profile","profile":"prof_b","name":"B"})).unwrap();
    run(&mux, json!({"cmd":"create-personal-group","group":"grp_b","name":"G","profile":"prof_b"}))
        .unwrap();
    run(
        &mux,
        json!({"cmd":"pin-workspace","session_id":"s","workspace_key":"k","profile":"prof_b"}),
    )
    .unwrap();
    let moved =
        run(&mux, json!({"cmd":"delete-profile","profile":"prof_b","move_to":"default"})).unwrap();
    assert_eq!(moved["moved_to"], "default");
    assert_eq!(moved["unpinned"], json!([]));
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(listed["groups"][0]["profile"], "default");
    assert!(
        listed["pins"]
            .as_array()
            .unwrap()
            .iter()
            .any(|pin| pin["profile"] == "default" && pin["workspace_key"] == "k")
    );
    let removed = run(&mux, json!({"cmd":"delete-personal-group","group":"grp_b"})).unwrap();
    assert_eq!(removed["group"], "grp_b");
    // The raw delete is the same recoverable delete as workspace_group.delete.
    let closed = mux.read_registry_state(crate::state::closed_history_store::closed_items).unwrap();
    assert_eq!(closed[0]["group"]["id"], "grp_b", "the raw delete is recorded: {closed:?}");
}

/// Delete Space into another space moves the space's sidebar document items
/// (a Pinned link by its `room`, a group by its `profile`) in the delete's
/// own commit. The app used to send that as a second change after the
/// delete answered, planned from records that could be stale, and its
/// refusal showed as "The sidebar did not make this move." (Leo, 2026-11-14).
#[test]
fn deleting_a_space_into_another_moves_its_document_items_in_the_same_commit() {
    use cmux_layout_reducer::sidebar_doc::{Body, PINNED_SECTION_ID};
    let mux = personal_mux();
    run(&mux, json!({"cmd":"create-profile","profile":"prof_b","name":"B"})).unwrap();
    mux.state_sidebar_apply(
        &WorkspaceMutation::local("space-delete-test", crate::Actor::local_user()),
        "sidebar.apply",
        json!({"ops": [
            {"op": "item.add", "item": {"id": "itm_link", "body": {"type": "url", "url": "https://a.example"},
                                        "extra": {"room": "prof_b"}},
             "to": {"section": PINNED_SECTION_ID}},
            {"op": "item.add", "item": {"id": "itm_other", "body": {"type": "url", "url": "https://o.example"},
                                        "extra": {"room": "prof_other"}},
             "to": {"section": PINNED_SECTION_ID}},
            {"op": "group.create", "id": "itm_grp", "name": "G", "profile": "prof_b",
             "to": {"section": PINNED_SECTION_ID}},
        ]})
        .as_object()
        .unwrap(),
    )
    .unwrap();
    run(&mux, json!({"cmd":"delete-profile","profile":"prof_b","move_to":"default"})).unwrap();
    let doc = mux
        .read_registry_state(|connection| {
            crate::state::sidebar_doc_store::with_doc(connection, |doc| Ok(doc.clone()))
        })
        .unwrap();
    let room = |id: &str| doc.item(id).unwrap().extra.get("room").cloned();
    assert_eq!(
        room("itm_link"),
        Some(json!("default")),
        "the space's link stayed in the deleted space"
    );
    assert_eq!(room("itm_other"), Some(json!("prof_other")), "another space's link moved");
    match &doc.item("itm_grp").unwrap().body {
        Body::Group { profile, .. } => {
            assert_eq!(
                profile.as_deref(),
                Some("default"),
                "the space's group stayed in the deleted space"
            );
        }
        body => panic!("itm_grp is not a group: {body:?}"),
    }
}

#[test]
fn sessions_register_import_once_and_forget() {
    let mux = personal_mux();
    run(&mux, json!({"cmd":"create-profile","profile":"prof_work","name":"Work"})).unwrap();
    let put = run(
        &mux,
        json!({"cmd":"put-session","session_id":"remote-1","machine_name":"build-box","session_name":"main",
               "transport":{"kind":"ssh","host":"build-box"},"capabilities":["profiles-v1"],"follow_with":"prof_work"}),
    )
    .unwrap();
    assert_eq!(put["created"], true);
    assert_eq!(put["session"]["migrated"], false);
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    let follows_of = |id: &str| {
        listed["profiles"]
            .as_array()
            .unwrap()
            .iter()
            .find(|profile| profile["id"] == id)
            .unwrap()["follows"]
            .clone()
    };
    assert!(follows_of("default").as_array().unwrap().contains(&json!("remote-1")));
    assert_eq!(follows_of("prof_work"), json!(["remote-1"]));
    let refreshed = run(
        &mux,
        json!({"cmd":"put-session","session_id":"remote-1","transport":{"kind":"ssh","host":"build-box"}}),
    )
    .unwrap();
    assert_eq!(refreshed["created"], false);
    assert_eq!(refreshed["session"]["machine_name"], "build-box");
    let import = json!({"cmd":"import-session-organization","session_id":"remote-1",
        "groups":[{"id":"grp_shared","name":"Shared","color":"red","collapsed":true}],
        "workspaces":[{"workspace_key":"w1","group":"grp_shared"},{"workspace_key":"w2"}]});
    assert_eq!(run(&mux, import.clone()).unwrap()["imported"], true);
    let before = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(run(&mux, import).unwrap()["imported"], false);
    let after = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert_eq!(before, after);
    let w1 = after["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["workspace_key"] == "w1")
        .unwrap()
        .clone();
    assert_eq!(w1["group"], "grp_shared");
    run(&mux, json!({"cmd":"pin-workspace","session_id":"remote-1","workspace_key":"w1","profile":"prof_work"})).unwrap();
    assert!(run(&mux, json!({"cmd":"forget-session","session_id":"remote-1"})).is_err());
    let forgotten =
        run(&mux, json!({"cmd":"forget-session","session_id":"remote-1","force":true})).unwrap();
    assert_eq!(forgotten["changed"], true);
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    assert!(
        listed["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .all(|session| session["session_id"] != "remote-1")
    );
    assert!(
        listed["workspaces"].as_array().unwrap().iter().all(|row| row["session_id"] != "remote-1")
    );
    assert_eq!(listed["pins"], json!([]));
}

/// Forget of a host: a workspace of This Mac pinned to the host's Space (its
/// default session) is unpinned, so it lists in the Default Space; a pin of
/// This Mac's to another Space stays.
#[test]
fn forget_session_unpins_other_sessions_workspaces_from_its_space() {
    let mux = personal_mux();
    run(&mux, json!({"cmd":"create-profile","profile":"prof_host","name":"Host"})).unwrap();
    run(&mux, json!({"cmd":"create-profile","profile":"prof_mine","name":"Mine"})).unwrap();
    run(
        &mux,
        json!({"cmd":"put-session","session_id":"remote-1","transport":{"kind":"ssh","host":"build-box"}}),
    )
    .unwrap();
    run(
        &mux,
        json!({"cmd":"update-profile","profile":"prof_host","default_session_id":"Remote-1"}),
    )
    .unwrap();
    for (key, profile) in [("moved", "prof_host"), ("kept", "prof_mine")] {
        run(&mux, json!({"cmd":"pin-workspace","session_id":"this-mac","workspace_key":key,"profile":profile}))
            .unwrap();
    }
    run(&mux, json!({"cmd":"forget-session","session_id":"remote-1","force":true})).unwrap();
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    let pins = listed["pins"].as_array().unwrap();
    assert!(pins.iter().all(|pin| pin["workspace_key"] != "moved"), "{pins:?}");
    assert!(pins.iter().any(|pin| pin["workspace_key"] == "kept"), "{pins:?}");
}

#[test]
fn repeated_session_puts_emit_no_personal_changed() {
    let mux = personal_mux();
    let request = json!({"cmd":"put-session","session_id":"remote-1","machine_name":"build-box",
        "session_name":"main","transport":{"kind":"ssh","host":"build-box"},
        "capabilities":["profiles-v1"]});
    let first = run(&mux, request.clone()).unwrap();
    assert_eq!(first["created"], true);
    let before = revision(&mux);
    let events = mux.subscribe();
    for _ in 0..16 {
        let repeated = run(&mux, request.clone()).unwrap();
        assert_eq!(repeated["created"], false);
        assert_eq!(repeated["session"], first["session"]);
    }
    assert_eq!(revision(&mux), before);
    assert!(!events.try_iter().any(|event| matches!(event, MuxEvent::PersonalChanged { .. })));
    let mut changed = request;
    changed["machine_name"] = json!("renamed-box");
    let updated = run(&mux, changed).unwrap();
    assert_eq!(updated["session"]["machine_name"], "renamed-box");
    assert_eq!(updated["created"], false);
    assert_eq!(revision(&mux), before + 1);
    assert!(events.try_iter().any(|event| matches!(event, MuxEvent::PersonalChanged { .. })));
}

/// The app records each connected session with the capabilities its
/// `identify` returned (SessionRegistrar). This daemon's own list must be
/// accepted as it is: a refused `put-session` leaves the machine out of the
/// registry, and the next launch does not restore it (P-AUSTIN B7a).
#[test]
fn put_session_records_this_daemons_whole_capability_list() {
    let mux = personal_mux();
    let identity = run(&mux, json!({"cmd":"identify"})).unwrap();
    let capabilities = identity["capabilities"].clone();
    let put = run(
        &mux,
        json!({"cmd":"put-session","session_id":"remote-1","transport":{"kind":"ssh","host":"build-box"},
               "capabilities":capabilities}),
    )
    .expect("put-session accepts the capability list identify returned");
    assert_eq!(put["session"]["capabilities"], capabilities);
    let listed = run(&mux, json!({"cmd":"list-personal"})).unwrap();
    let recorded = listed["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|session| session["session_id"] == "remote-1")
        .expect("the session is in the registry");
    assert_eq!(recorded["capabilities"], capabilities);
}

/// A daemon advertises one `agent-session-start-endpoint-harness:NAME`
/// capability per harness it can start with an endpoint credential. The
/// registry refused the `:` ("must be 1-64 of [a-z0-9._-]"), so the app's
/// `put-session` failed on every such daemon and the machine was left out of
/// the restore registry.
#[test]
fn put_session_accepts_endpoint_harness_capabilities() {
    let mux = personal_mux();
    let capabilities = json!([
        "agent-session-start-endpoint-harness:gemini",
        "agent-session-start-endpoint-harness:opencode",
        "profiles-v1"
    ]);
    let put = run(
        &mux,
        json!({"cmd":"put-session","session_id":"remote-1","transport":{"kind":"ssh","host":"build-box"},
               "capabilities":capabilities}),
    )
    .expect("put-session accepts a harness capability with a colon");
    assert_eq!(put["session"]["capabilities"], capabilities);
    let refused = run(
        &mux,
        json!({"cmd":"put-session","session_id":"remote-2","transport":{"kind":"ssh","host":"build-box"},
               "capabilities":[":leading-colon"]}),
    );
    assert!(refused.is_err(), "a token still starts with a letter");
}

/// `personal-mixed-order-v1`: groups and loose workspaces share one
/// personal order (`workspace_group.update {top_index}`).
#[test]
fn identify_advertises_the_mixed_personal_order() {
    let mux = personal_mux();
    let identity = run(&mux, json!({"cmd":"identify"})).unwrap();
    assert!(
        identity["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value == "personal-mixed-order-v1")
    );
}

/// `workspace-group-icon-v1`: a personal workspace group has an icon
/// (`workspace_group.update {icon}`, `list-personal` groups).
#[test]
fn identify_advertises_workspace_group_icons() {
    let mux = personal_mux();
    let identity = run(&mux, json!({"cmd":"identify"})).unwrap();
    assert!(
        identity["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value == "workspace-group-icon-v1")
    );
}

/// `workspace-group-pin-v1`: a personal workspace group can be pinned
/// (saved) (`workspace_group.update {pinned}`, `list-personal` groups).
#[test]
fn identify_advertises_workspace_group_pins() {
    let mux = personal_mux();
    let identity = run(&mux, json!({"cmd":"identify"})).unwrap();
    assert!(
        identity["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value == "workspace-group-pin-v1")
    );
}

/// cx-d0d.41 (`personal-remote-localhost-v1`): a workspace's own
/// remote-localhost choice is personal state. `set-personal-workspace`
/// takes `remote_localhost` (true or false; null clears back to the
/// `browser.remoteLocalhost` setting), the row and `list-personal` carry it,
/// and it leaves the row's other fields alone.
#[test]
fn a_personal_workspace_keeps_its_own_remote_localhost_choice() {
    let mux = personal_mux();
    let identity = run(&mux, json!({"cmd":"identify"})).unwrap();
    assert!(
        identity["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|value| value == "personal-remote-localhost-v1"),
        "identify does not advertise personal-remote-localhost-v1"
    );
    let key = json!({"session_id":"remote-1","workspace_key":"build-box-ws"});
    let set = |fields: Value| {
        let mut request = json!({"cmd":"set-personal-workspace"});
        for source in [&key, &fields] {
            for (name, value) in source.as_object().unwrap() {
                request[name] = value.clone();
            }
        }
        run(&mux, request).unwrap()
    };
    let listed = |mux: &Arc<Mux>| {
        run(mux, json!({"cmd":"list-personal"})).unwrap()["workspaces"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["workspace_key"] == "build-box-ws")
            .cloned()
            .unwrap()
    };

    let row = set(json!({"theme":"Nord"}));
    assert!(row["workspace"]["remote_localhost"].is_null(), "a new row follows the setting");
    let row = set(json!({"remote_localhost": false}));
    assert_eq!(row["changed"], true);
    assert_eq!(row["workspace"]["remote_localhost"], false);
    assert_eq!(listed(&mux)["remote_localhost"], false);
    assert_eq!(listed(&mux)["theme"], "Nord", "the choice changed another field");
    let before = revision(&mux);
    assert_eq!(set(json!({"remote_localhost": false}))["changed"], false);
    assert_eq!(revision(&mux), before, "an unchanged choice committed a revision");
    assert_eq!(set(json!({"remote_localhost": true}))["workspace"]["remote_localhost"], true);
    let cleared = set(json!({"remote_localhost": null}));
    assert!(cleared["workspace"]["remote_localhost"].is_null(), "null does not clear the choice");
    assert_eq!(listed(&mux)["theme"], "Nord");
}

/// `forget-session` takes the machine's sidebar rows with its record: its
/// machine section with everything in it and its pinned workspace (issue
/// 74711: sections of deleted Cloud machines outlived them until the sidebar
/// refused new ones). A section whose record was already gone goes too, and
/// this Mac's own section never does.
#[test]
fn forgetting_a_session_takes_its_sidebar_section_and_placements() {
    use cmux_layout_reducer::sidebar_doc::{Doc, PINNED_SECTION_ID, machine_section_id};
    let mux = personal_mux();
    let own =
        run(&mux, json!({"cmd":"identify"})).unwrap()["registry_id"].as_str().unwrap().to_string();
    run(&mux, json!({"cmd":"put-session","session_id":"remote-1","transport":{"kind":"cloud","machine":"vm-1"}}))
        .unwrap();
    let apply = |ops: Value| {
        mux.state_sidebar_apply(
            &WorkspaceMutation::local("forget-session-sidebar-test", crate::Actor::local_user()),
            "sidebar.apply",
            json!({ "ops": ops }).as_object().unwrap(),
        )
        .unwrap();
    };
    apply(json!([
        {"op": "adopt", "refs": [
            {"session_id": "remote-1", "workspace_id": "ws_a"},
            {"session_id": "remote-1", "workspace_id": "ws_b"},
            {"session_id": "remote-2", "workspace_id": "ws_c"},
        ]},
    ]));
    let doc = || -> Doc {
        mux.read_registry_state(|connection| {
            crate::state::sidebar_doc_store::with_doc(connection, |doc| Ok(doc.clone()))
        })
        .unwrap()
    };
    let pinned = doc()
        .section_items(&machine_section_id("remote-1"))
        .iter()
        .find(|item| item.body.workspace().is_some_and(|r| r.workspace_id == "ws_b"))
        .map(|item| item.id.clone())
        .unwrap();
    apply(json!([{"op": "pin", "items": [pinned.clone()]}]));
    assert_eq!(doc().item(&pinned).unwrap().section, PINNED_SECTION_ID);

    // The app forgets with `force` (a pinned workspace would refuse otherwise).
    let forgotten =
        run(&mux, json!({"cmd":"forget-session","session_id":"remote-1","force":true})).unwrap();
    assert_eq!(forgotten["changed"], true);
    let after = doc();
    assert!(after.machine_section("remote-1").is_none(), "the section outlived its machine");
    assert!(after.item(&pinned).is_none(), "its pinned workspace stayed");
    assert!(
        after
            .items_unordered()
            .all(|item| item.body.workspace().is_none_or(|r| r.session_id != "remote-1"))
    );
    assert!(after.machine_section("remote-2").is_some(), "another machine's section went");

    // No record left (it outlived its record before this fix): the section still goes.
    let forgotten = run(&mux, json!({"cmd":"forget-session","session_id":"remote-2"})).unwrap();
    assert_eq!(forgotten["changed"], true);
    assert!(doc().machine_section("remote-2").is_none());
    // Again: nothing changes.
    let again = run(&mux, json!({"cmd":"forget-session","session_id":"remote-2"})).unwrap();
    assert_eq!(again["changed"], false);

    // This Mac's own section is never forgotten from the sidebar.
    let before = doc().machine_section(&own).map(|section| section.id.clone());
    let _ = run(&mux, json!({"cmd":"forget-session","session_id":own}));
    assert_eq!(doc().machine_section(&own).map(|section| section.id.clone()), before);
}
