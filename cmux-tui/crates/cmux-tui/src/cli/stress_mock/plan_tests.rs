use super::*;
use std::collections::{BTreeMap, HashSet};

#[test]
fn five_hundred_seats_spread_over_groups_with_loose_rows() {
    let seats = seats(500, 8, 1);
    assert_eq!(seats.len(), 500);
    let mut per_group: BTreeMap<Option<String>, usize> = BTreeMap::new();
    for s in &seats {
        *per_group.entry(s.group.clone()).or_default() += 1;
    }
    assert_eq!(per_group.get(&None), Some(&50), "every tenth row is loose");
    assert_eq!(per_group.len(), 9, "8 groups and the loose rows: {per_group:?}");
    assert!(per_group.values().all(|n| *n >= 50), "{per_group:?}");
}

#[test]
fn keys_are_unique_lowercase_uuids_and_stable_per_seed() {
    let seats = seats(500, 8, 7);
    let keys: HashSet<&str> = seats.iter().map(|s| s.key.as_str()).collect();
    assert_eq!(keys.len(), 500);
    for k in &keys {
        assert_eq!(k.len(), 36, "{k}");
        assert_eq!(k.chars().filter(|c| *c == '-').count(), 4, "{k}");
        assert_eq!(k.as_bytes()[14], b'4', "{k}");
        assert!(
            k.chars().all(|c| c == '-' || c.is_ascii_digit() || ('a'..='f').contains(&c)),
            "{k}"
        );
    }
    assert_eq!(key(7, 3), key(7, 3));
    assert_ne!(key(7, 3), key(8, 3));
}

#[test]
fn names_are_unique() {
    let seats = seats(500, 8, 1);
    let names: HashSet<&str> = seats.iter().map(|s| s.name.as_str()).collect();
    assert_eq!(names.len(), 500);
}

#[test]
fn groups_are_clamped() {
    assert!(seats(30, 0, 1).iter().filter_map(|s| s.group.as_deref()).all(|g| g == "Stress Alpha"));
    let many: HashSet<String> = seats(200, 99, 1).into_iter().filter_map(|s| s.group).collect();
    assert_eq!(many.len(), MAX_GROUPS);
}

#[test]
fn prompts_are_what_a_person_types() {
    let mut rng = Rng::new(3);
    let prompts: Vec<String> = (0..400).map(|_| prompt(&mut rng)).collect();
    assert!(prompts.iter().all(|p| !p.to_lowercase().contains("mock")), "a prompt names the mock");
    assert!(prompts.iter().collect::<HashSet<_>>().len() > 5);
}

#[test]
fn pick_idle_never_picks_a_busy_seat() {
    let mut rng = Rng::new(1);
    let busy: Vec<bool> = (0..50).map(|i| i % 3 != 0).collect();
    for _ in 0..500 {
        let i = pick_idle(&mut rng, &busy).expect("an idle seat");
        assert!(!busy[i]);
    }
    assert_eq!(pick_idle(&mut rng, &[true, true]), None);
}

#[test]
fn gaps_follow_the_rate() {
    let mut rng = Rng::new(1);
    let gaps: Vec<u64> = (0..1000).map(|_| gap_ms(&mut rng, 4.0)).collect();
    let mean = gaps.iter().sum::<u64>() / gaps.len() as u64;
    assert!((200..300).contains(&mean), "{mean}");
    assert!(gaps.iter().all(|g| (125..=375).contains(g)));
}

#[test]
fn the_other_workspaces_mix_busy_terminals_and_live_pages_over_the_groups() {
    let made = extras(32, 16, 8);
    assert_eq!(made.len(), 48);
    let terminals: Vec<&Extra> =
        made.iter().filter(|e| matches!(e.shows, Shows::Terminal { .. })).collect();
    assert_eq!(terminals.len(), 32);
    for e in &made {
        match &e.shows {
            Shows::Terminal { argv } => assert!(!argv.is_empty(), "{e:?}"),
            Shows::Browser { url } => assert!(url.starts_with("https://"), "{e:?}"),
        }
    }
    let names: HashSet<&str> = made.iter().map(|e| e.name.as_str()).collect();
    assert_eq!(names.len(), 48, "unique names");
    let groups: HashSet<Option<&str>> = made.iter().map(|e| e.group.as_deref()).collect();
    assert!(groups.contains(&None), "some loose rows");
    assert_eq!(groups.len(), 9, "all 8 groups and loose rows: {groups:?}");
    assert!(extras(0, 0, 8).is_empty());
}

#[test]
fn a_chat_clear_ended_is_never_picked_again() {
    let sessions: Vec<String> = ["a", "b", "c"].iter().map(|s| (*s).to_owned()).collect();
    // `clear` ended b; c is mid-turn.
    let listed = still_listed(&sessions, &["a".to_owned(), "c".to_owned()]);
    assert_eq!(listed, vec![true, false, true]);
    let blocked = closed_or_busy(&[false, false, true], &listed);
    let mut rng = Rng::new(7);
    for _ in 0..200 {
        assert_eq!(pick_idle(&mut rng, &blocked), Some(0));
    }
    // After `clear` the state file is gone: nothing is listed, nothing is picked.
    let none = still_listed(&sessions, &[]);
    assert_eq!(pick_idle(&mut rng, &closed_or_busy(&[false; 3], &none)), None);
}

/// `run --churn` opens each new seat past every index given before, a retired one's too, so a
/// name is never given twice in one run.
#[test]
fn a_churned_seat_never_takes_a_retired_seats_index() {
    let mut made = seats(5, 3, 1);
    assert_eq!(next_index(&made, 0), 5);
    // The highest is retired: the floor churn saved keeps its index given out.
    made.retain(|s| s.index != 4);
    assert_eq!(next_index(&made, 5), 5);
    assert_eq!(next_index(&[], 7), 7);
    let fresh = seat_at(5, 3, "k".into());
    assert_eq!((fresh.index, fresh.key.as_str(), fresh.session.as_deref()), (5, "k", None));
    let seeded = seats(6, 3, 1).remove(5);
    assert_eq!(fresh, Seat { key: "k".into(), ..seeded }, "named as a seed names it");
}
