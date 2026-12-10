//! `personal-changed` carries the rows that changed (`delta.rs`): applied
//! to the `list-personal` the previous event stated, they give the
//! `list-personal` now, so a frontend needs no refetch per Cmd-N.

use super::*;
use crate::workspace_registry::personal_store::{PersonalGroup, PersonalWorkspace};

fn texts(rows: &[&str]) -> Vec<String> {
    rows.iter().map(|row| (*row).to_string()).collect()
}

fn workspace(key: &str, index: usize) -> PersonalWorkspace {
    PersonalWorkspace {
        session_id: "s".into(),
        workspace_key: key.into(),
        index,
        group: None,
        browser_profile_id: None,
        theme: None,
        remote_localhost: None,
    }
}

fn snapshot(revision: u64, keys: &[&str]) -> PersonalSnapshot {
    PersonalSnapshot {
        personal_revision: revision,
        workspaces: keys.iter().enumerate().map(|(index, key)| workspace(key, index)).collect(),
        ..Default::default()
    }
}

fn listed(snapshot: &PersonalSnapshot) -> Value {
    serde_json::to_value(snapshot).unwrap()
}

fn personal_changes(events: &crate::MuxEventReceiver) -> Vec<(u64, Option<Arc<Value>>)> {
    events
        .try_iter()
        .filter_map(|event| match event {
            MuxEvent::PersonalChanged { personal_revision, delta } => {
                Some((personal_revision, delta))
            }
            _ => None,
        })
        .collect()
}

#[test]
fn the_splice_spans_from_the_first_row_that_differs_to_the_last() {
    assert_eq!(splice(&texts(&["a", "b"]), &texts(&["n", "a", "b"])), (0, 0, 0..1));
    assert_eq!(splice(&texts(&["a", "b"]), &texts(&["a", "b", "n"])), (2, 0, 2..3));
    assert_eq!(splice(&texts(&["a", "b", "c"]), &texts(&["a", "c"])), (1, 1, 1..1));
    assert_eq!(splice(&texts(&["a", "b", "c"]), &texts(&["a", "x", "c"])), (1, 1, 1..2));
    assert_eq!(splice(&texts(&["a", "a"]), &texts(&["a", "a", "a"])), (2, 0, 2..3));
    assert_eq!(splice(&texts(&["a", "b", "c"]), &texts(&["c", "b", "a"])), (0, 3, 0..3));
    assert_eq!(splice(&texts(&[]), &texts(&[])), (0, 0, 0..0));
}

#[test]
fn a_row_placed_at_the_top_is_one_row_not_every_shifted_index() {
    let keys: Vec<String> = (0..2_000).map(|n| format!("k{n}")).collect();
    let keys: Vec<&str> = keys.iter().map(String::as_str).collect();
    let before = snapshot(7, &keys);
    let mut placed = vec!["new"];
    placed.extend(&keys);
    let after = snapshot(8, &placed);
    let (_, stated) = step(None, &before).unwrap();
    let (delta, _) = step(Some(&stated), &after).unwrap();
    let delta = delta.expect("a one-row change carries its row");
    assert_eq!(delta["base_revision"], 7);
    assert_eq!(delta["workspaces"]["at"], 0);
    assert_eq!(delta["workspaces"]["remove"], 0);
    assert_eq!(delta["workspaces"]["insert"].as_array().unwrap().len(), 1);
    assert_eq!(delta.as_object().unwrap().len(), 2, "only the workspaces list changed: {delta}");
    assert_eq!(apply(&listed(&before), 8, &delta), Some(listed(&after)));
}

#[test]
fn every_list_applies_and_a_group_row_that_changed_comes_whole() {
    let mut before = snapshot(3, &["a", "b", "c"]);
    before.groups.push(PersonalGroup {
        id: "g".into(),
        profile: "default".into(),
        name: "G".into(),
        color: None,
        collapsed: false,
        index: 0,
        top_index: Some(2),
        icon: None,
        pinned: false,
    });
    let mut after = snapshot(5, &["a", "c", "d"]);
    after.workspaces[1].group = Some("g".into());
    after.groups = before.groups.clone();
    after.groups[0].collapsed = true;
    let (_, stated) = step(None, &before).unwrap();
    let (delta, _) = step(Some(&stated), &after).unwrap();
    let delta = delta.unwrap();
    assert_eq!(delta["groups"]["insert"][0]["collapsed"], true);
    assert_eq!(apply(&listed(&before), 5, &delta), Some(listed(&after)));
}

#[test]
fn no_delta_without_a_stated_state_or_past_the_row_bound() {
    let before = snapshot(1, &["a"]);
    assert_eq!(step(None, &before).unwrap().0, None);
    let many: Vec<String> = (0..=MAX_SPLICE_ROWS).map(|n| format!("n{n}")).collect();
    let mut keys: Vec<&str> = many.iter().map(String::as_str).collect();
    keys.push("a");
    let (_, stated) = step(None, &before).unwrap();
    assert_eq!(step(Some(&stated), &snapshot(2, &keys)).unwrap().0, None);
}

#[test]
fn a_delta_applies_only_to_its_base() {
    let before = snapshot(4, &["a"]);
    let after = snapshot(5, &["n", "a"]);
    let (_, stated) = step(None, &before).unwrap();
    let delta = step(Some(&stated), &after).unwrap().0.unwrap();
    assert_eq!(apply(&listed(&snapshot(3, &["a"])), 5, &delta), None);
    let mut out_of_range = delta.clone();
    out_of_range["workspaces"]["at"] = json!(9);
    assert_eq!(apply(&listed(&before), 5, &out_of_range), None);
}

/// The daemon's own events: a room created, then a workspace created (whose
/// row writes no event of its own) and the next personal write. Each event's
/// delta applied to the `list-personal` before it gives the one after it.
#[test]
fn each_personal_changed_carries_what_list_personal_moved_by() {
    let mux = Mux::new_for_test("personal-delta", crate::SurfaceOptions::default());
    // The first event states the base; it carries no rows.
    mux.emit_personal_changed(0);
    let events = mux.subscribe();
    let before = serde_json::to_value(mux.personal_snapshot().unwrap()).unwrap();
    let input = crate::workspace_registry::ProfileInput {
        id: Some("prof_work".into()),
        name: "Work".into(),
        ..Default::default()
    };
    mux.personal_mutation(|registry| registry.create_profile(input)).unwrap();
    let after_room = serde_json::to_value(mux.personal_snapshot().unwrap()).unwrap();
    let changes = personal_changes(&events);
    assert_eq!(changes.len(), 1, "{changes:?}");
    let (revision, delta) = changes[0].clone();
    assert_eq!(json!(revision), after_room["personal_revision"]);
    let delta = delta.expect("a room created carries its row");
    assert_eq!(delta["profiles"]["insert"][0]["id"], "prof_work");
    assert_eq!(apply(&before, revision, &delta), Some(after_room.clone()));

    let mutation = crate::WorkspaceMutation::daemon("delta-create", "test-client").unwrap();
    mux.resource_create_empty_workspace(Some("API".into()), None, None, &mutation).unwrap();
    let created = serde_json::to_value(mux.personal_snapshot().unwrap()).unwrap();
    assert_ne!(created["personal_revision"], after_room["personal_revision"], "no personal row");
    // The create's commit states its own personal row (TRY-7: nothing did, so the next event's base missed).
    let changes = personal_changes(&events);
    assert_eq!(
        changes.len(),
        1,
        "the create's personal row sent {} personal-changed",
        changes.len()
    );
    let (revision, delta) = changes.last().cloned().unwrap();
    assert_eq!(json!(revision), created["personal_revision"]);
    let delta = delta.expect("a created workspace carries its row");
    assert_eq!(delta["workspaces"]["insert"].as_array().unwrap().len(), 1, "{delta}");
    assert_eq!(delta["workspaces"]["remove"], 0);
    assert_eq!(apply(&after_room, revision, &delta), Some(created));
}

/// An event that states the state the previous one stated carries an empty
/// delta on that base, so a frontend that holds it does nothing.
#[test]
fn a_second_event_for_the_same_state_carries_nothing_to_apply() {
    let mux = Mux::new_for_test("personal-delta-again", crate::SurfaceOptions::default());
    mux.emit_personal_changed(0);
    let events = mux.subscribe();
    mux.emit_personal_changed(0);
    let (revision, delta) = personal_changes(&events).pop().unwrap();
    let delta = delta.unwrap();
    assert_eq!(delta, Arc::new(json!({"base_revision": revision})));
}
