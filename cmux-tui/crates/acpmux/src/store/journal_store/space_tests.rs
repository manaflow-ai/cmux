use super::*;

fn whole(home: &Path) -> bool {
    std::fs::metadata(home.join(RESERVE)).is_ok_and(|m| m.len() == RESERVE_BYTES)
}

/// The first start writes the reserve; its sync holds up nobody.
#[test]
fn the_store_opens_without_waiting_for_the_reserves_sync() {
    let home = tempfile::tempdir().unwrap();
    let slow = Duration::from_secs(20);
    let _slow = crate::config::startup_seams::slow_syncs(home.path(), slow);
    let started = std::time::Instant::now();
    let space = Space::open(home.path(), Arc::new(AtomicBool::new(false)));
    assert!(started.elapsed() < slow, "the open waited for the disk");
    assert!(whole(home.path()) && !space.is_full());
}

/// A power loss before the sync can leave no reserve or a short one: the next start writes it.
#[test]
fn a_reserve_cut_short_by_a_power_loss_is_written_again() {
    for left in [None, Some(0), Some(RESERVE_BYTES / 2)] {
        let home = tempfile::tempdir().unwrap();
        if let Some(len) = left {
            std::fs::File::create(home.path().join(RESERVE)).unwrap().set_len(len).unwrap();
        }
        let space = Space::open(home.path(), Arc::new(AtomicBool::new(false)));
        assert!(whole(home.path()) && !space.is_full(), "{left:?}");
    }
}

/// A disk with no room for the reserve still starts the store in the full state.
#[test]
fn a_start_without_room_for_the_reserve_is_full_at_once() {
    let home = tempfile::tempdir().unwrap();
    set_test_free(home.path(), Some(0));
    let ending = Arc::new(AtomicBool::new(false));
    let space = Space::open(home.path(), Arc::clone(&ending));
    assert!(space.is_full() && !home.path().join(RESERVE).exists());
    ending.store(true, Ordering::SeqCst);
    set_test_free(home.path(), None);
}
