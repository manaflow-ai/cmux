#![cfg(acpmux_tests_hub)]

use super::*;
use std::sync::{
    Arc,
    atomic::{AtomicUsize, Ordering},
};

/// A long background checkpoint fold stops at a bounded interval when its shutdown signal fires,
/// rather than holding the daemon's handoff persistence open until the whole chat is read.
#[tokio::test]
async fn a_checkpoint_fold_cancels_without_saving_after_shutdown() {
    let log = hosted_log_of(500, 2);
    let (hub, root) = hub_with(1, &log).await;
    let session = hub.resolve("chat0").unwrap();
    hub.catch_up(&session);
    let settled = hub.settled_seq(&session);
    let checks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let signal = checks.clone();
    let (point, read) = hub.fold_checkpoint_reading_until(&session, "inc", settled, move || {
        signal.fetch_add(1, Ordering::SeqCst) > 0
    });
    assert!(point.is_none(), "a cancelled fold must not produce a checkpoint");
    assert_eq!(read, 0, "a cancelled fold must report no completed read");
    assert!(
        checks.load(Ordering::SeqCst) >= 2,
        "the fold should check again after starting: {}",
        checks.load(Ordering::SeqCst)
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}
