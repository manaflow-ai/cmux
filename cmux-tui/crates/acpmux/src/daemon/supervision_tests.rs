use super::*;

/// The daemon answers nobody before its owner record is written, so that write waits for no disk
/// sync (each one held every client's first connection on a busy disk).
#[test]
fn a_start_writes_its_owner_record_without_waiting_for_the_disk() {
    let home = tempfile::tempdir().unwrap();
    let files = files(home.path());
    let syncs = crate::config::startup_seams::Count::syncs(home.path());
    let owner = claim(&files).unwrap();
    assert_eq!(syncs.get(), 0, "the start waited for the disk");
    // Whole for a reader at once.
    assert_eq!(record::load(&files.owner).record(), Some(&owner));
    assert!(owner.is_current());
}

/// What a power loss between the write and its sync can leave: no record, an empty or zeroed one,
/// or the one before. The next start takes the home over from each.
#[test]
fn a_start_after_a_power_loss_takes_over_whatever_owner_record_is_left() {
    let whole = {
        let home = tempfile::tempdir().unwrap();
        let files = files(home.path());
        claim(&files).unwrap();
        std::fs::read(&files.owner).unwrap()
    };
    let left: [(&str, Option<Vec<u8>>); 4] = [
        ("none", None),
        ("empty", Some(Vec::new())),
        ("zeroed", Some(vec![0; whole.len()])),
        ("the one before", Some(whole)),
    ];
    for (what, bytes) in left {
        let home = tempfile::tempdir().unwrap();
        let files = files(home.path());
        if let Some(bytes) = bytes {
            std::fs::write(&files.owner, bytes).unwrap();
        }
        let _ = ends::settle_previous(&files, &[], &write);
        let owner = claim(&files).unwrap_or_else(|e| panic!("{what}: {e}"));
        assert!(owner.is_current(), "{what}");
        assert_eq!(record::load(&files.owner).record(), Some(&owner), "{what}");
    }
}
