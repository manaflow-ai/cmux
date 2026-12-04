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
fn prompts_mix_ordinary_and_forced_states() {
    let mut rng = Rng::new(3);
    let prompts: Vec<String> = (0..400).map(|_| prompt(&mut rng)).collect();
    for want in ["mock:approval", "mock:error", "mock:long", "mock:plan"] {
        assert!(prompts.iter().any(|p| p.contains(want)), "no {want}");
    }
    let plain = prompts.iter().filter(|p| !p.contains("mock:")).count();
    assert!(plain > 200, "most prompts are ordinary: {plain}");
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
