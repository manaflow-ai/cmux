//! `reply_to.rs`: the table that keeps a gone session's answering session.

use super::*;
use serde_json::json;

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("acpmux-reply-to-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

#[test]
fn a_kept_name_answers_after_a_restart() {
    let d = dir("restart");
    let mut t = Table::at(Some(d.clone()));
    assert!(t.note("turn-1", "boss"));
    assert!(!t.note("turn-1", "boss"), "the same entry again is no change");
    t.save();
    let mut again = Table::at(Some(d.clone()));
    assert_eq!(again.lookup("turn-1").as_deref(), Some("boss"));
    assert_eq!(again.lookup("turn-2"), None);
    let _ = std::fs::remove_dir_all(d);
}

#[test]
fn the_table_keeps_the_newest_names() {
    let mut t = Table::at(None);
    for n in 0..KEPT + 5 {
        t.note(&format!("turn-{n}"), "boss");
    }
    assert_eq!(t.lookup("turn-0"), None);
    assert_eq!(t.lookup(&format!("turn-{}", KEPT + 4)).as_deref(), Some("boss"));
    t.note("turn-9", "other");
    assert_eq!(t.lookup("turn-9").as_deref(), Some("other"), "a later entry replaces one");
}

#[test]
fn a_seed_names_whole_names_and_prefixes() {
    let d = dir("seed");
    std::fs::create_dir_all(&d).unwrap();
    std::fs::write(
        d.join(SEED),
        json!({"old-1": "first", "old-*": "boss", "old-long-*": "longer", "*": "everyone"})
            .to_string(),
    )
    .unwrap();
    let mut t = Table::at(Some(d.clone()));
    assert_eq!(t.lookup("old-1").as_deref(), Some("first"));
    assert_eq!(t.lookup("old-77").as_deref(), Some("boss"));
    assert_eq!(t.lookup("old-long-3").as_deref(), Some("longer"), "the longest prefix wins");
    assert_eq!(t.lookup("old-"), None, "a prefix alone is no name");
    assert_eq!(t.lookup("new-1"), None, "a bare `*` names nothing");
    t.note("old-77", "kept");
    assert_eq!(t.lookup("old-77").as_deref(), Some("kept"), "a kept name beats the seed");
    let _ = std::fs::remove_dir_all(d);
}

#[test]
fn a_row_names_its_answerer_and_only_resting_rows_redirect() {
    assert_eq!(of_row(&json!({"tags": {TAG: " boss "}})), Some("boss"));
    assert_eq!(of_row(&json!({"tags": {TAG: {"value": "boss"}}})), Some("boss"));
    assert_eq!(of_row(&json!({"tags": {TAG: ""}})), None);
    assert_eq!(of_row(&json!({"name": "x"})), None);
    for s in ["idle", "closed", "disconnected"] {
        assert!(is_resting(s), "{s}");
    }
    for s in ["running", "ready", "waiting"] {
        assert!(!is_resting(s), "{s}");
    }
}
