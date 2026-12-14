//! The change set of `list-personal`'s workspace rows: what the daemon writes, a client applies
//! to the same rows, whatever was added, removed or moved; and anything it cannot be sure of is
//! refused, so the client reads the reply whole.

use super::*;
use proptest::prelude::*;

/// The rows of `keys` as `list-personal` has them: each with its place as `index`.
fn rows(keys: &[&str]) -> Vec<Value> {
    keys.iter()
        .enumerate()
        .map(|(index, key)| {
            json!({"session_id": "s", "workspace_key": key, "index": index, "group": null,
                   "browser_profile_id": null, "theme": null, "remote_localhost": null})
        })
        .collect()
}

fn round_trip(before: &[&str], after: &[&str]) -> Value {
    let (before, after) = (rows(before), rows(after));
    let changes = changes(&before, &after).expect("a change of the order");
    assert_eq!(apply(&before, &changes), Some(after), "{changes}");
    changes
}

fn placed(changes: &Value) -> Vec<(Value, String)> {
    changes["placed"]
        .as_array()
        .unwrap()
        .iter()
        .map(|entry| {
            (entry["after"].clone(), entry["row"]["workspace_key"].as_str().unwrap().to_string())
        })
        .collect()
}

#[test]
fn a_row_added_at_the_end_is_one_row_placed_after_the_last() {
    let changes = round_trip(&["a", "b", "c"], &["a", "b", "c", "d"]);
    assert_eq!(changes["removed"], json!([]));
    assert_eq!(
        placed(&changes),
        vec![(json!({"session_id": "s", "workspace_key": "c"}), "d".to_string())]
    );
    assert_eq!(changes["count"], 4);
    // The row goes without its index: the client numbers the rows.
    assert!(changes["placed"][0]["row"].get("index").is_none(), "{changes}");
}

/// With an index, a row put first would change every row after it; named by the row before it,
/// it is one row however long the list is.
#[test]
fn a_row_put_first_in_a_long_list_is_still_one_row() {
    let before: Vec<String> = (0..1_200).map(|n| format!("w{n}")).collect();
    let before: Vec<&str> = before.iter().map(String::as_str).collect();
    let mut after = vec!["new"];
    after.extend(&before);
    let changes = round_trip(&before, &after);
    assert_eq!(placed(&changes), vec![(Value::Null, "new".to_string())]);
    assert!(changes.to_string().len() < 400, "{} bytes", changes.to_string().len());
}

#[test]
fn a_row_removed_is_named_and_no_row_is_placed() {
    let changes = round_trip(&["a", "b", "c"], &["a", "c"]);
    assert_eq!(changes["removed"], json!([{"session_id": "s", "workspace_key": "b"}]));
    assert_eq!(changes["placed"], json!([]));
}

#[test]
fn a_row_moved_is_the_only_row_placed() {
    let changes = round_trip(&["a", "b", "c", "d", "e"], &["e", "a", "b", "c", "d"]);
    assert_eq!(placed(&changes), vec![(Value::Null, "e".to_string())]);
    let changes = round_trip(&["a", "b", "c", "d", "e"], &["b", "c", "d", "a", "e"]);
    assert_eq!(
        placed(&changes),
        vec![(json!({"session_id": "s", "workspace_key": "d"}), "a".to_string())]
    );
}

#[test]
fn rows_added_one_after_another_each_name_the_one_before() {
    let changes = round_trip(&["a"], &["x", "y", "a", "z"]);
    assert_eq!(
        placed(&changes),
        vec![
            (Value::Null, "x".to_string()),
            (json!({"session_id": "s", "workspace_key": "x"}), "y".to_string()),
            (json!({"session_id": "s", "workspace_key": "a"}), "z".to_string()),
        ]
    );
}

#[test]
fn nothing_changed_is_an_empty_change_set_that_applies() {
    let changes = round_trip(&["a", "b"], &["a", "b"]);
    assert_eq!(changes["removed"], json!([]));
    assert_eq!(changes["placed"], json!([]));
}

/// A row that stays and changed its group is not a change of the order: no change set, and the
/// client reads the reply whole.
#[test]
fn a_row_that_stays_and_changed_its_group_has_no_change_set() {
    let before = rows(&["a", "b"]);
    let mut after = rows(&["a", "b"]);
    after[1]["group"] = json!("g1");
    assert_eq!(changes(&before, &after), None);
    // Its place alone is not a change of the row.
    let mut moved = rows(&["b", "a"]);
    moved[0]["index"] = json!(0);
    assert!(changes(&before, &moved).is_some());
}

#[test]
fn rows_without_a_key_or_with_one_key_twice_have_no_change_set() {
    let good = rows(&["a", "b"]);
    assert_eq!(changes(&good, &rows(&["a", "a"])), None);
    assert_eq!(changes(&rows(&["a", "a"]), &good), None);
    let mut keyless = rows(&["a", "b"]);
    keyless[0].as_object_mut().unwrap().remove("workspace_key");
    assert_eq!(changes(&good, &keyless), None);
    assert_eq!(changes(&keyless, &good), None);
}

/// What a client must not take: each of these leaves the rows held as they are (`None`).
#[test]
fn a_change_set_the_client_cannot_be_sure_of_is_refused() {
    let before = rows(&["a", "b", "c"]);
    let good = changes(&before, &rows(&["a", "b", "c", "d"])).unwrap();
    assert!(apply(&before, &good).is_some());
    let with = |edit: &dyn Fn(&mut Value)| {
        let mut changed = good.clone();
        edit(&mut changed);
        changed
    };

    // Applied to other rows than the sender compared with: the row before is not held, or the
    // order that results is not the sender's.
    assert_eq!(apply(&rows(&["a", "b"]), &good), None, "the row it names is not held");
    assert_eq!(apply(&rows(&["b", "a", "c"]), &good), None, "another order");
    assert_eq!(apply(&rows(&["a", "b", "c", "x"]), &good), None, "another count");
    // A part a newer sender added.
    assert_eq!(apply(&before, &with(&|c| c["groups"] = json!([]))), None);
    assert_eq!(apply(&before, &with(&|c| c["placed"][0]["under"] = json!("g"))), None);
    // A row with an index, a row without a key, a row placed twice.
    assert_eq!(apply(&before, &with(&|c| c["placed"][0]["row"]["index"] = json!(3))), None);
    assert_eq!(
        apply(
            &before,
            &with(&|c| {
                c["placed"][0]["row"].as_object_mut().unwrap().remove("session_id");
            })
        ),
        None
    );
    assert_eq!(
        apply(
            &before,
            &with(&|c| {
                let again = c["placed"][0].clone();
                c["placed"].as_array_mut().unwrap().push(again);
            })
        ),
        None
    );
    // A row said gone that is not held, or that is placed too.
    assert_eq!(
        apply(
            &before,
            &with(&|c| c["removed"] = json!([{"session_id": "s", "workspace_key": "zz"}]))
        ),
        None
    );
    assert_eq!(
        apply(
            &before,
            &with(&|c| c["removed"] = json!([{"session_id": "s", "workspace_key": "d"}]))
        ),
        None
    );
    // Missing parts.
    for part in ["removed", "placed", "count", "order"] {
        assert_eq!(
            apply(
                &before,
                &with(&|c| {
                    c.as_object_mut().unwrap().remove(part);
                })
            ),
            None,
            "without {part}"
        );
    }
    assert_eq!(apply(&before, &json!([])), None);
}

#[test]
fn the_digest_tells_orders_and_key_boundaries_apart() {
    let digest = |keys: &[(&str, &str)]| order_digest(keys.iter().copied());
    assert_eq!(digest(&[("s", "a"), ("s", "b")]), digest(&[("s", "a"), ("s", "b")]));
    assert_ne!(digest(&[("s", "a"), ("s", "b")]), digest(&[("s", "b"), ("s", "a")]));
    assert_ne!(digest(&[("s", "ab")]), digest(&[("sa", "b")]));
    assert_ne!(digest(&[("s", "a")]), digest(&[("s", "a"), ("", "")]));
    assert_eq!(digest(&[]).len(), 16);
}

proptest! {
    /// Any list to any other list of the same kind of rows: rows added, removed and moved at once.
    /// What the daemon writes, the client applies to exactly the daemon's rows; and it never
    /// places more rows than are new or out of their old order.
    #[test]
    fn any_change_of_the_order_round_trips(
        before in proptest::collection::vec(0u16..60, 0..40),
        after in proptest::collection::vec(0u16..80, 0..40),
    ) {
        let unique = |keys: Vec<u16>| {
            let mut seen = std::collections::HashSet::new();
            keys.into_iter().filter(|key| seen.insert(*key)).map(|key| format!("w{key}")).collect::<Vec<_>>()
        };
        let (before, after) = (unique(before), unique(after));
        let before_rows = rows(&before.iter().map(String::as_str).collect::<Vec<_>>());
        let after_rows = rows(&after.iter().map(String::as_str).collect::<Vec<_>>());
        let changes = changes(&before_rows, &after_rows).expect("a change of the order");
        prop_assert_eq!(apply(&before_rows, &changes), Some(after_rows), "{}", changes);
        let new = after.iter().filter(|key| !before.contains(key)).count();
        let stayed = after.len() - new;
        // At least one row that stays keeps its place.
        let most = new + stayed.saturating_sub(1);
        prop_assert!(changes["placed"].as_array().unwrap().len() <= most, "{}", changes);
        prop_assert_eq!(
            changes["removed"].as_array().unwrap().len(),
            before.iter().filter(|key| !after.contains(key)).count()
        );
    }
}
