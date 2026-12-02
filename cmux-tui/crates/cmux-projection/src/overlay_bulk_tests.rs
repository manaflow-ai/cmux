use std::time::Duration;

use super::{BATCH_BYTES, BATCH_FLOOR, BATCH_WINDOW, BulkOptions, batch_cap};

/// Bulk options for a test: no pause, the disk budget whatever the temp disk has free, and a
/// fixed batch, so the asks a test counts do not depend on a measured rate.
pub(in crate::overlay) fn bulk_options(inflight: usize) -> BulkOptions {
    BulkOptions {
        pause: Duration::ZERO,
        inflight,
        disk_reserve: 0,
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
