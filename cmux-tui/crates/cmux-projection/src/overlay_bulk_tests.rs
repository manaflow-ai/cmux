use std::time::Duration;

use super::{
    BATCH_BYTES, BATCH_FLOOR, BATCH_WINDOW, BulkOptions, DEFAULT_DISK_CEILING, DEFAULT_DISK_SHARE,
    batch_cap, disk_cap,
};

/// Bulk options for a test: no pause, the disk budget whatever the temp disk has free (no share
/// or ceiling of it), and a fixed batch, so the asks a test counts do not depend on a measured rate.
pub(in crate::overlay) fn bulk_options(inflight: usize) -> BulkOptions {
    BulkOptions {
        pause: Duration::ZERO,
        inflight,
        disk_reserve: 0,
        disk_share: 100,
        disk_ceiling: u64::MAX,
        window: None,
        ..Default::default()
    }
}

#[test]
fn a_bulk_batch_fits_the_links_window_between_its_floor_and_its_cap() {
    let window = Some(BATCH_WINDOW);
    // Before the first sample the batches are small: an agent's first read is never behind 64 MiB.
    assert_eq!(batch_cap(0, 4, window), BATCH_FLOOR);
    // 100 Mbit: 12.5 MB/s for 750 ms between four asks.
    assert_eq!(batch_cap(12_500_000, 4, window), 2_343_750);
    // A slow uplink keeps the floor; a fast one the old cap.
    assert_eq!(batch_cap(250_000, 4, window), BATCH_FLOOR);
    assert_eq!(batch_cap(1_000_000_000, 4, window), BATCH_BYTES);
    assert_eq!(batch_cap(u64::MAX, 0, window), BATCH_BYTES);
    // No window: the fixed size, as before.
    assert_eq!(batch_cap(0, 4, None), BATCH_BYTES);
}

/// The copy fills at most half the machine's disk and 16 GiB, whatever room is left: a machine's
/// other half is for what the chat writes, and the rest of a big folder stays read on demand.
#[test]
fn a_bulk_copy_fills_at_most_its_share_of_the_disk_and_its_ceiling() {
    const GIB: u64 = 1024 * 1024 * 1024;
    let cap = |total| disk_cap(total, DEFAULT_DISK_SHARE, DEFAULT_DISK_CEILING);
    // sm's 16 GiB disk: 8 GiB; md's 32 GiB: 16 GiB; lg's 64 GiB and up: the ceiling.
    assert_eq!(cap(16 * GIB), 8 * GIB);
    assert_eq!(cap(32 * GIB), 16 * GIB);
    assert_eq!(cap(64 * GIB), 16 * GIB);
    assert_eq!(cap(256 * GIB), 16 * GIB);
    // A disk that cannot be read is no room at all.
    assert_eq!(cap(0), 0);
    // A share past 100 is all of it; no ceiling is the share alone.
    assert_eq!(disk_cap(10 * GIB, 250, u64::MAX), 10 * GIB);
    assert_eq!(disk_cap(u64::MAX, 100, u64::MAX), u64::MAX);
    assert_eq!(disk_cap(u64::MAX, 50, u64::MAX), u64::MAX / 2);
}
