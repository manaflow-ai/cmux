//! A tab ack costs the same however many notifications the registry stores.
//!
//! Aziz 2026-12-07: on a 1,400-workspace session (a 5.4 GB registry) each
//! tab ack held the registry lock for 150 ms at the median and 2 s at most
//! (312 holds, 58.7 s, in under 3 hours), and `terminal.get`,
//! `session.journal.append` and the sidebar reads waited behind it. The ack
//! ended with a delete that read the outcome of every `notification.create`
//! receipt stored, and those receipts are never compacted. These tests count
//! SQLite VM steps (deterministic, unlike wall time) and rows.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::json;

use super::*;

fn notification_id(index: usize) -> String {
    format!("notification_{index:032x}")
}

/// Committed `notification.create` receipts `from..to`, one revision each,
/// as the daemon stores them.
fn notification_receipts(registry: &WorkspaceRegistry, range: std::ops::Range<usize>) {
    let db = registry.connection.get();
    let tx = db.unchecked_transaction().unwrap();
    for index in range {
        let outcome = json!({
            "kind": "success",
            "value": {
                "id": notification_id(index),
                "title": "Agent finished",
                "body": "The turn ended and waits for a reply.",
                "level": "info",
            },
        });
        tx.execute(
            "INSERT INTO resource_effect_receipts(
               idempotency_key, operation, fingerprint, intent_json, state,
               outcome_json, committed_revision
             ) VALUES(?1, 'notification.create', '{}', '{}', 'committed', ?2, ?3)",
            params![format!("notify-{index}"), outcome.to_string(), i64::try_from(index).unwrap()],
        )
        .unwrap();
    }
    tx.commit().unwrap();
}

/// SQLite VM steps of acknowledging `ids`, counted in batches of 16.
fn ack_steps(registry: &mut WorkspaceRegistry, ids: &[String]) -> u64 {
    let steps = Arc::new(AtomicU64::new(0));
    let counter = steps.clone();
    registry
        .connection
        .get()
        .progress_handler(
            16,
            Some(move || {
                counter.fetch_add(16, Ordering::Relaxed);
                false
            }),
        )
        .unwrap();
    registry.ack_notifications_durable(ids, 1, Vec::new(), None).unwrap();
    registry.connection.get().progress_handler(0, None::<fn() -> bool>).unwrap();
    steps.load(Ordering::Relaxed)
}

fn ack_count(registry: &WorkspaceRegistry) -> i64 {
    registry
        .connection
        .get()
        .query_row("SELECT COUNT(*) FROM notification_acks", [], |row| row.get(0))
        .unwrap()
}

/// A first ack and a repeated one (a chat's tab is acked again on each
/// view of the chat) read no notification receipt: their cost does not
/// follow the number stored.
#[test]
fn a_tab_ack_does_not_read_the_stored_notification_receipts() {
    const RECEIPTS: usize = 4_000;
    let mut registry = WorkspaceRegistry::in_memory("ack-cost").unwrap();
    notification_receipts(&registry, 0..2);
    let first_few = ack_steps(&mut registry, &[notification_id(0)]);
    let again_few = ack_steps(&mut registry, &[notification_id(0)]);

    notification_receipts(&registry, 2..RECEIPTS);
    let first_many = ack_steps(&mut registry, &[notification_id(1)]);
    let again_many = ack_steps(&mut registry, &[notification_id(1)]);

    assert_eq!(ack_count(&registry), 2, "both acknowledgements are stored");
    eprintln!(
        "tab ack VM steps, 2 -> {RECEIPTS} notification receipts: first {first_few} -> \
         {first_many}, repeated {again_few} -> {again_many}"
    );
    assert!(
        first_many.saturating_sub(first_few) < 512,
        "a first ack reads the stored notification receipts: {first_few} -> {first_many} \
         VM steps with {RECEIPTS} receipts"
    );
    assert!(
        again_many.saturating_sub(again_few) < 512,
        "a repeated ack reads the stored notification receipts: {again_few} -> {again_many} \
         VM steps with {RECEIPTS} receipts"
    );
}

/// The acknowledgements an ack no longer deletes are dropped when the
/// registry opens: those of the retained window stay, the rest go, so the
/// table stays bounded by the ledger.
#[test]
fn opening_the_registry_drops_acks_outside_the_retained_window() {
    const RECEIPTS: usize = 300;
    const WINDOW: usize = 256;
    let root =
        std::env::temp_dir().join(format!("cmux-notification-acks-at-open-{}", new_uuid_v4()));
    let mut registry = WorkspaceRegistry::open(&root, "acks-at-open").unwrap();
    notification_receipts(&registry, 0..RECEIPTS);
    let ids = (0..RECEIPTS).map(notification_id).collect::<Vec<_>>();
    registry.ack_notifications_durable(&ids, 1, Vec::new(), None).unwrap();
    // One whose receipt is gone, as the delete in the ack dropped it.
    registry
        .connection
        .get()
        .execute(
            "INSERT INTO notification_acks(notification_id, acked_at_ms)
             VALUES('notification_long_gone', 1)",
            [],
        )
        .unwrap();
    assert_eq!(ack_count(&registry), i64::try_from(RECEIPTS).unwrap() + 1);
    drop(registry);

    let reopened = WorkspaceRegistry::open(&root, "acks-at-open").unwrap();
    let kept = reopened.acked_notification_ids().unwrap();
    assert_eq!(kept.len(), WINDOW, "the open keeps the acks of the retained window only");
    let oldest_kept = RECEIPTS - WINDOW;
    assert!(kept.contains(&notification_id(RECEIPTS - 1)), "the newest ack stays");
    assert!(kept.contains(&notification_id(oldest_kept)), "the window's oldest ack stays");
    assert!(!kept.contains(&notification_id(oldest_kept - 1)), "an ack past the window goes");
    assert!(!kept.contains("notification_long_gone"), "an ack with no receipt goes");
    drop(reopened);
    let _ = fs::remove_dir_all(root);
}
