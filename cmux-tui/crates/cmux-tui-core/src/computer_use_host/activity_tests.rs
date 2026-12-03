use serde_json::json;

use super::{ActivityTable, FORGET_AFTER_MS, LIMIT};

#[test]
fn lines_become_rows_newest_first_and_an_end_removes_one() {
    let mut table = ActivityTable::default();
    assert!(table.take(
        &json!({"type": "activity", "session": "a", "label": "Codex",
                "app": {"id": "com.apple.Notes", "name": "Notes", "pid": 9}, "at_ms": 100}),
        1_000,
    ));
    assert!(table.take(
        &json!({"type": "activity", "session": "b", "label": "Claude Code", "at_ms": 200, "stopped": true}),
        1_000,
    ));
    assert_eq!(
        table.rows(),
        json!([
            {"session": "b", "label": "Claude Code", "last_action_ms": 200, "stopped": true},
            {"session": "a", "label": "Codex", "last_action_ms": 100,
             "app": {"id": "com.apple.Notes", "name": "Notes", "pid": 9}},
        ])
    );
    // The same line again changes nothing.
    assert!(!table.take(
        &json!({"session": "b", "label": "Claude Code", "at_ms": 200, "stopped": true}),
        1_000
    ));
    assert!(table.take(&json!({"session": "b", "ended": true}), 1_000));
    assert!(!table.take(&json!({"session": "b", "ended": true}), 1_000));
    assert_eq!(table.rows().as_array().unwrap().len(), 1);
}

#[test]
fn quiet_sessions_are_forgotten_and_the_list_is_bounded() {
    let mut table = ActivityTable::default();
    table.take(&json!({"session": "old", "label": "x", "at_ms": 0}), 0);
    table.take(
        &json!({"session": "new", "label": "x", "at_ms": FORGET_AFTER_MS + 5}),
        FORGET_AFTER_MS + 5,
    );
    let rows = table.rows();
    assert_eq!(rows.as_array().unwrap().len(), 1, "{rows}");
    assert_eq!(rows[0]["session"], "new");
    for n in 0..(LIMIT + 3) {
        let at = FORGET_AFTER_MS + 10 + i64::try_from(n).unwrap();
        table.take(&json!({"session": format!("s{n}"), "label": "x", "at_ms": at}), at);
    }
    assert_eq!(table.rows().as_array().unwrap().len(), LIMIT);
    assert!(table.clear());
    assert!(!table.clear());
}

#[test]
fn what_reaches_the_person_is_bounded_and_bad_lines_are_ignored() {
    let mut table = ActivityTable::default();
    assert!(!table.take(&json!({"label": "no session"}), 0));
    assert!(!table.take(&json!({"session": "x".repeat(300)}), 0));
    table.take(
        &json!({"session": "a", "label": format!("a\n{}", "b".repeat(200)),
                "app": {"id": "i", "name": "n", "pid": 0}, "at_ms": 1}),
        1,
    );
    let row = &table.rows()[0];
    assert_eq!(row["label"].as_str().unwrap().chars().count(), 80);
    assert!(row["app"].get("pid").is_none(), "a zero pid is no process");
}

#[test]
fn prune_with_and_next_expiry_ms_drop_idle_sessions_without_new_events() {
    let mut table = ActivityTable::default();
    assert!(table.is_empty());
    assert_eq!(table.next_expiry_ms(1_000, 500), None);
    assert!(table.take_with(&json!({"session": "a", "label": "x", "at_ms": 1_000}), 1_000, 500));
    assert!(table.take_with(&json!({"session": "b", "label": "x", "at_ms": 1_200}), 1_200, 500));
    assert_eq!(table.next_expiry_ms(1_200, 500), Some(300));
    assert!(!table.prune_with(1_500, 500), "exact boundary is still kept");
    assert!(table.prune_with(1_501, 500), "session a expired");
    assert_eq!(table.rows().as_array().unwrap().len(), 1);
    assert_eq!(table.rows()[0]["session"], "b");
    assert_eq!(table.next_expiry_ms(1_501, 500), Some(199));
    assert!(table.prune_with(1_701, 500), "session b expired");
    assert!(table.is_empty());
    assert_eq!(table.next_expiry_ms(1_701, 500), None);
}
