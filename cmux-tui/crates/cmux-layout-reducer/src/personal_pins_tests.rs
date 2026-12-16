//! The change set of `list-personal`'s room pins: what the daemon writes, a client applies to the
//! same pins, whatever was pinned, unpinned or moved to another room; and anything it cannot be
//! sure of is refused, so the client reads the reply whole.

use super::*;
use proptest::prelude::*;

/// Pins as `list-personal` has them: in the order of their keys.
fn pins(entries: &[(&str, &str)]) -> Vec<Value> {
    let mut sorted: Vec<&(&str, &str)> = entries.iter().collect();
    sorted.sort();
    sorted
        .into_iter()
        .map(|(workspace, profile)| {
            json!({"session_id": "s", "workspace_key": workspace, "profile": profile})
        })
        .collect()
}

fn round_trip(before: &[(&str, &str)], after: &[(&str, &str)]) -> Value {
    let (before, after) = (pins(before), pins(after));
    let changes = changes(&before, &after).expect("a change set");
    assert_eq!(apply(&before, &changes), Some(after), "{changes}");
    changes
}

#[test]
fn a_new_workspaces_pin_is_one_put() {
    let changes = round_trip(&[("a", "work")], &[("a", "work"), ("b", "work")]);
    assert_eq!(changes["removed"], json!([]));
    assert_eq!(
        changes["put"],
        json!([{"session_id": "s", "workspace_key": "b", "profile": "work"}])
    );
    assert_eq!(changes["count"], json!(2));
}

#[test]
fn an_unpin_and_a_move_to_another_room_are_said() {
    let changes =
        round_trip(&[("a", "work"), ("b", "work"), ("c", "home")], &[("a", "home"), ("c", "home")]);
    assert_eq!(changes["removed"], json!([{"session_id": "s", "workspace_key": "b"}]));
    assert_eq!(
        changes["put"],
        json!([{"session_id": "s", "workspace_key": "a", "profile": "home"}])
    );
}

#[test]
fn nothing_changed_is_an_empty_change_set_that_applies() {
    let changes = round_trip(&[("a", "work")], &[("a", "work")]);
    assert_eq!(changes["removed"], json!([]));
    assert_eq!(changes["put"], json!([]));
}

#[test]
fn pins_of_two_sessions_keep_the_order_of_their_keys() {
    let before = vec![
        json!({"session_id": "a", "workspace_key": "z", "profile": "work"}),
        json!({"session_id": "b", "workspace_key": "a", "profile": "work"}),
    ];
    let after = vec![
        json!({"session_id": "a", "workspace_key": "m", "profile": "home"}),
        json!({"session_id": "a", "workspace_key": "z", "profile": "work"}),
        json!({"session_id": "b", "workspace_key": "a", "profile": "work"}),
    ];
    let changes = changes(&before, &after).unwrap();
    assert_eq!(apply(&before, &changes), Some(after));
}

#[test]
fn a_list_no_change_set_can_say_is_refused() {
    let good = pins(&[("a", "work")]);
    // A pin with a part this build does not know.
    let wider = vec![json!({"session_id": "s", "workspace_key": "a", "profile": "work", "x": 1})];
    assert_eq!(changes(&wider, &good), None);
    assert_eq!(changes(&good, &wider), None);
    // Out of the order of their keys, and a key twice.
    let unordered = vec![
        json!({"session_id": "s", "workspace_key": "b", "profile": "work"}),
        json!({"session_id": "s", "workspace_key": "a", "profile": "work"}),
    ];
    assert_eq!(changes(&good, &unordered), None);
    let twice = vec![good[0].clone(), good[0].clone()];
    assert_eq!(changes(&good, &twice), None);
}

#[test]
fn a_change_set_for_other_pins_is_refused() {
    let before = pins(&[("a", "work"), ("b", "work")]);
    let after = pins(&[("a", "work")]);
    let unpin = changes(&before, &after).unwrap();
    // The pin said gone is not held.
    assert_eq!(apply(&after, &unpin), None);
    // The client holds a pin the sender did not know of: the count and the digest differ.
    let more = pins(&[("a", "work"), ("b", "work"), ("c", "work")]);
    assert_eq!(apply(&more, &unpin), None);
    // The same count, another room: the digest differs.
    let other_room = pins(&[("a", "home"), ("b", "work")]);
    assert_eq!(apply(&other_room, &unpin), None);
}

#[test]
fn a_change_set_with_a_part_this_build_does_not_know_is_refused() {
    let before = pins(&[("a", "work")]);
    let mut changes = changes(&before, &before).unwrap();
    changes["later"] = json!([]);
    assert_eq!(apply(&before, &changes), None);
    let mut put = super::changes(&before, &pins(&[("a", "work"), ("b", "work")])).unwrap();
    put["put"][0]["x"] = json!(1);
    assert_eq!(apply(&before, &put), None);
    // A pin both gone and put, and one put twice.
    let both = json!({"removed": [{"session_id": "s", "workspace_key": "a"}],
                      "put": [{"session_id": "s", "workspace_key": "a", "profile": "work"}],
                      "count": 1, "digest": pins_digest(&before).unwrap()});
    assert_eq!(apply(&before, &both), None);
    let twice = json!({"removed": [],
                       "put": [{"session_id": "s", "workspace_key": "b", "profile": "work"},
                               {"session_id": "s", "workspace_key": "b", "profile": "work"}],
                       "count": 2,
                       "digest": pins_digest(&pins(&[("a", "work"), ("b", "work")])).unwrap()});
    assert_eq!(apply(&before, &twice), None);
}

fn some_pins() -> impl Strategy<Value = Vec<(String, String)>> {
    proptest::collection::btree_map("[a-f]{1,2}", "(work|home|play)", 0..12)
        .prop_map(|map| map.into_iter().collect())
}

proptest! {
    /// Whatever was pinned, unpinned or moved: the client ends with the sender's pins.
    #[test]
    fn any_change_applies_to_the_senders_pins(before in some_pins(), after in some_pins()) {
        let list = |entries: &[(String, String)]| -> Vec<Value> {
            entries
                .iter()
                .map(|(workspace, profile)| {
                    json!({"session_id": "s", "workspace_key": workspace, "profile": profile})
                })
                .collect()
        };
        let (before, after) = (list(&before), list(&after));
        let changes = changes(&before, &after).expect("a change set");
        prop_assert_eq!(apply(&before, &changes), Some(after));
    }
}
