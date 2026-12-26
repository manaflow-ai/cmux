use serde_json::json;

use super::*;

const SINCE: u64 = 1_798_254_799_000;

fn status(stops: &[(u64, &[&str])]) -> String {
    let recent: Vec<_> = stops
        .iter()
        .map(|(at, lost)| {
            let lost: Vec<_> = lost.iter().map(|n| json!({"id": n, "name": n})).collect();
            json!({"stoppedAtMs": at, "turnsLost": lost.len(), "lost": lost})
        })
        .collect();
    json!({"running": true, "updateTurns": {"recent": recent}}).to_string()
}

fn ls(rows: &[(&str, &str)]) -> String {
    let rows: Vec<_> = rows.iter().map(|(n, s)| json!({"name": n, "status": s})).collect();
    json!({"sessions": rows}).to_string()
}

/// [`count`] with look N reading `looks[N]` (the status, the list), and how many looks it took.
fn counted(at_restart: &[&str], looks: &[(String, String)]) -> (Option<u32>, usize) {
    let at_restart: Vec<String> = at_restart.iter().map(|s| (*s).to_owned()).collect();
    let look = std::cell::Cell::new(0);
    let lost = count(
        &at_restart,
        SINCE,
        |args| {
            let (status, ls) = &looks[look.get()];
            Some((true, if args.contains(&"ls") { ls.clone() } else { status.clone() }))
        },
        || {
            look.set(look.get() + 1);
            look.get() < looks.len()
        },
    );
    (lost, look.get().min(looks.len() - 1) + 1)
}

/// The message came after the updater's list and before acpmux stopped, and never ran.
#[test]
fn a_turn_begun_after_the_updaters_list_counts_when_it_is_lost() {
    let look = (status(&[(SINCE + 1_900, &["late"])]), ls(&[("late", "idle")]));
    assert_eq!(counted(&[], &[look.clone(), look]), (Some(1), 2));
}

/// The same message, started again by the next daemon: cut, and not lost.
#[test]
fn a_cut_turn_that_runs_again_is_not_lost() {
    let cut = status(&[(SINCE + 1_900, &["late"])]);
    let looks = [
        (cut.clone(), ls(&[("late", "idle")])),
        (cut.clone(), ls(&[("late", "running")])),
        (cut, ls(&[("late", "idle")])),
    ];
    assert_eq!(counted(&[], &looks), (Some(0), 2));
}

/// acpmux writes its count after it serves: an answer without it is looked at again.
#[test]
fn the_count_waits_for_acpmux_to_count_this_stop() {
    let before = status(&[(SINCE - 60_000, &["an-older-stop"])]);
    let rows = ls(&[("late", "disconnected"), ("an-older-stop", "idle")]);
    let after = status(&[(SINCE - 60_000, &["an-older-stop"]), (SINCE + 5, &["late"])]);
    let looks = [(before, rows.clone()), (after.clone(), rows.clone()), (after, rows)];
    assert_eq!(counted(&[], &looks), (Some(1), 3));
}

/// A build that does not count its stops, and an acpmux that does not run: as before.
#[test]
fn without_acpmux_s_count_the_updaters_list_counts() {
    let none = || json!({"running": true}).to_string();
    let rows = ls(&[("cut", "idle"), ("kept", "running")]);
    assert_eq!(counted(&["cut", "kept"], &[(none(), rows)]), (Some(1), 1));
    assert_eq!(counted(&[], &[(none(), String::new())]), (Some(0), 1));
    assert_eq!(counted(&["cut"], &[(none(), String::new())]), (None, 1));
    let mut waits = 0;
    let off = count(
        &[],
        SINCE,
        |_| None,
        || {
            waits += 1;
            true
        },
    );
    assert_eq!((off, waits), (Some(0), 0));
}

/// Named by both lists, a session counts once.
#[test]
fn a_session_on_both_lists_counts_once() {
    let look = (status(&[(SINCE, &["both", "late"])]), ls(&[("both", "idle"), ("late", "ready")]));
    assert_eq!(counted(&["both"], &[look]), (Some(1), 1));
}
