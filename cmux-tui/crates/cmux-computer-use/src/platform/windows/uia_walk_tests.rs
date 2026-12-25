//! Budget-boundary behavior without a UI Automation provider or display.

use super::walk_next;
use std::cell::Cell;

#[test]
fn uia_walk_next_uses_one_uncached_probe_at_each_limit() {
    // Simulate the boundary for a wide set of depth-capped nodes. None of
    // their children should have a property or pattern cache built.
    let probes = Cell::new(0);
    let caches = Cell::new(0);
    let mut truncated = false;
    for i in 0..1024 {
        let next = walk_next(
            true,
            &mut truncated,
            || {
                probes.set(probes.get() + 1);
                i % 2 == 0
            },
            || {
                caches.set(caches.get() + 1);
                Some(i)
            },
        );
        assert_eq!(next, None);
    }
    assert_eq!(probes.get(), 1024);
    assert_eq!(caches.get(), 0);
    assert!(truncated);
}

#[test]
fn uia_walk_next_reads_cache_only_for_reachable_elements() {
    let probes = Cell::new(0);
    let caches = Cell::new(0);
    let mut truncated = false;
    let next = walk_next(
        false,
        &mut truncated,
        || {
            probes.set(probes.get() + 1);
            true
        },
        || {
            caches.set(caches.get() + 1);
            Some(42)
        },
    );
    assert_eq!(next, Some(42));
    assert_eq!(probes.get(), 0);
    assert_eq!(caches.get(), 1);
    assert!(!truncated);
}

#[test]
fn uia_walk_next_preserves_complete_leaf_and_previous_truncation() {
    for already_truncated in [false, true] {
        let mut truncated = already_truncated;
        let next = walk_next(true, &mut truncated, || false, || Some(42));
        assert_eq!(next, None);
        assert_eq!(truncated, already_truncated);
    }
    let mut truncated = false;
    let next = walk_next(false, &mut truncated, || true, || None::<u32>);
    assert_eq!(next, None);
    assert!(!truncated);
}
