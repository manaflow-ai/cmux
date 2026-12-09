use super::*;

fn row(id: &str, status: &'static str, mid_turn: bool) -> Row {
    Row { id: id.into(), name: format!("n-{id}"), status, mid_turn }
}

#[test]
fn a_restart_notes_only_the_sessions_mid_turn() {
    let rows = [
        row("running", "running", true),
        row("asking", "waiting", false),
        row("harness-turn", "ready", true),
        row("idle", "idle", false),
        row("ready", "ready", false),
        row("closed-mid", "closed", true),
    ];
    let note = pending("old 2026-11-24", "update: handover", &rows, 5);
    assert_eq!(note["schema"], json!(SCHEMA));
    assert_eq!(note["turnsAtRestart"], 3);
    let ids: Vec<_> =
        note["sessions"].as_array().unwrap().iter().map(|s| s["id"].clone()).collect();
    assert_eq!(ids, [json!("running"), json!("asking"), json!("harness-turn")]);
}

#[test]
fn the_next_daemon_counts_kept_and_cut_by_the_cloud_updaters_rule() {
    let before = [
        row("kept-running", "running", true),
        row("kept-ended", "running", true),
        row("kept-closed", "running", true),
        row("not-adopted", "running", true),
        row("died", "waiting", false),
        row("gone", "running", true),
    ];
    let note = pending("old", "SIGTERM", &before, 1);
    let after = [
        row("kept-running", "running", true),
        row("kept-ended", "ready", false),
        row("kept-closed", "closed", false),
        row("not-adopted", "idle", false),
        row("died", "disconnected", false),
    ];
    let out = result(&note, "new", &after, 9);
    assert_eq!(out["turnsAtRestart"], 6);
    assert_eq!(out["turnsHandedOver"], 3);
    assert_eq!(out["turnsLost"], 3);
    assert_eq!(out["turnsUnchecked"], 0);
    assert_eq!(out["buildChanged"], true);
    let lost: Vec<_> = out["lost"].as_array().unwrap().iter().map(|s| s["id"].clone()).collect();
    assert_eq!(lost, [json!("not-adopted"), json!("died"), json!("gone")]);
}

#[test]
fn a_note_and_its_settle_round_trip_through_the_home_once() {
    let home = tempfile::tempdir().unwrap();
    assert_eq!(read_in(home.path()), Value::Null, "nothing counted yet");
    assert!(settle(home.path(), "new", &[]).is_none(), "no note, no count");

    note_at_stop(
        home.path(),
        "old",
        "update",
        &[row("a", "running", true), row("b", "running", true)],
    );
    let last = settle(home.path(), "new", &[row("a", "running", true)]).unwrap();
    assert_eq!((last["turnsHandedOver"].clone(), last["turnsLost"].clone()), (json!(1), json!(1)));
    assert!(!home.path().join(PENDING).exists(), "the note is read once");
    assert!(settle(home.path(), "new", &[]).is_none(), "a later start counts nothing again");

    note_at_stop(home.path(), "new", "update", &[]);
    settle(home.path(), "new", &[]).unwrap();
    let rec = read_in(home.path());
    assert_eq!(rec["last"]["turnsAtRestart"], 0);
    assert_eq!(rec["last"]["buildChanged"], false);
    assert_eq!(
        rec["totals"],
        json!({"restarts": 2, "turnsAtRestart": 2, "turnsHandedOver": 1, "turnsLost": 1})
    );
    assert_eq!(rec["recent"].as_array().unwrap().len(), 2);
}

#[test]
fn recent_keeps_ten_and_totals_keep_counting() {
    let mut rec = Value::Null;
    for i in 0..15u64 {
        rec =
            next(&rec, json!({"turnsAtRestart": 1, "turnsHandedOver": 1, "turnsLost": 0, "i": i}));
    }
    let recent = rec["recent"].as_array().unwrap();
    assert_eq!(recent.len(), 10);
    assert_eq!(recent[0]["i"], 5);
    assert_eq!(rec["totals"]["restarts"], 15);
    assert_eq!(rec["totals"]["turnsHandedOver"], 15);
}

#[test]
fn sessions_past_the_named_cap_count_as_unchecked_never_kept() {
    let before: Vec<Row> = (0..70).map(|i| row(&format!("s{i}"), "running", true)).collect();
    let note = pending("a", "b", &before, 0);
    assert_eq!(note["sessions"].as_array().unwrap().len(), 64);
    let out = result(&note, "a", &before, 0);
    assert_eq!(out["turnsHandedOver"], 64);
    assert_eq!(out["turnsUnchecked"], 6);
    assert_eq!(out["turnsLost"], 0);
}

#[test]
fn a_file_of_another_schema_reads_as_none_and_a_bad_note_is_ignored() {
    let home = tempfile::tempdir().unwrap();
    std::fs::write(path_in(home.path()), b"{\"schema\":\"other\"}").unwrap();
    assert_eq!(read_in(home.path()), Value::Null);
    std::fs::write(home.path().join(PENDING), b"not json").unwrap();
    assert!(settle(home.path(), "x", &[]).is_none());
}

fn restart(stopped: u64, served: u64, from: &str, to: &str) -> Value {
    let before = [row("a", "running", true), row("b", "running", true), row("c", "idle", false)];
    let note = pending(from, "update: handover", &before, stopped);
    let after = [row("a", "running", true), row("c", "idle", false)];
    result(&note, to, &after, served)
}

#[test]
fn the_result_names_the_sessions_it_handed_over() {
    let last = restart(1_000, 4_000, "old", "new");
    assert_eq!(kept_ids(&last), ["a"]);
    assert_eq!(last["turnsHandedOver"], 1);
    assert_eq!(last["turnsLost"], 1);
}

#[test]
fn an_update_with_a_visible_pause_gets_one_line_in_whole_seconds() {
    let line = pause_line(&restart(1_000, 4_400, "old", "new")).expect("a visible pause");
    assert_eq!(line["text"], "Updated cmux · 3 s");
    assert_eq!(line["cause"], "update");
    assert_eq!(line["gapMs"], 3_400);
    assert_eq!((line["from"].clone(), line["to"].clone()), (json!("old"), json!("new")));
}

#[test]
fn a_restart_of_the_same_build_says_restarted() {
    let line = pause_line(&restart(0, 1_000, "same", "same")).expect("a visible pause");
    assert_eq!(line["text"], "Restarted cmux · 1 s");
    assert_eq!(line["cause"], "restart");
    // Rounded to the nearest second: 1001 ms (the DEV build's handoff) reads 1 s, not 2.
    assert_eq!(
        pause_line(&restart(0, 1_001, "same", "same")).unwrap()["text"],
        "Restarted cmux · 1 s"
    );
}

#[test]
fn a_pause_too_short_to_see_draws_nothing() {
    assert!(pause_line(&restart(1_000, 1_999, "old", "new")).is_none());
    assert!(pause_line(&json!({"buildChanged": true})).is_none());
}
