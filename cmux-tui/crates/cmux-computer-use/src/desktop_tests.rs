//! Window outcome membership parity without a display or native application.

use super::*;

#[test]
fn window_id_delta_matches_membership_for_all_small_lists() {
    let mut lists = Vec::new();
    for len in 0..=4 {
        for mut encoded in 0..3usize.pow(len) {
            let mut ids = Vec::new();
            for _ in 0..len {
                ids.push(["1", "10", "2"][encoded % 3].to_string());
                encoded /= 3;
            }
            lists.push(ids);
        }
    }
    for before in &lists {
        for after in &lists {
            let opened: Vec<_> =
                after.iter().filter(|id| !before.contains(id)).map(String::as_str).collect();
            let closed: Vec<_> =
                before.iter().filter(|id| !after.contains(id)).map(String::as_str).collect();
            assert_eq!(
                window_id_delta(before, after),
                (opened, closed),
                "before={before:?}, after={after:?}"
            );
        }
    }
}

#[test]
fn unchanged_windows_still_report_other_world_effects() {
    let before = World {
        windows: vec!["1".into(), "10".into(), "2".into()],
        pasteboard: Some(1),
        front_pid: Some(10),
    };
    assert!(before.changes_since(&before).is_empty());
    let after = World { pasteboard: Some(2), front_pid: Some(20), ..before.clone() };
    assert_eq!(after.changes_since(&before), ["the pasteboard changed", FRONT_APP_CHANGED]);
    let after = World { windows: vec!["10".into(), "3".into()], ..before.clone() };
    assert_eq!(
        after.changes_since(&before),
        ["1 window(s) opened on screen", "2 window(s) closed"]
    );
}
