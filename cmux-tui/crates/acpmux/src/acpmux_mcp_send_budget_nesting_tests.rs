use super::*;

/// A relay started late in the call gets only what is left, never its full wait.
#[tokio::test(start_paused = true)]
async fn the_relay_deadline_is_cut_to_the_calls_end() {
    let start = tokio::time::Instant::now();
    let call_end = start + CALL_BUDGET;
    assert_eq!(relay_deadline(call_end), start + RELAY_WAIT);
    tokio::time::advance(CALL_BUDGET - Duration::from_secs(3)).await;
    assert_eq!(relay_deadline(call_end), call_end);
}

/// The steps nest: each inner wait is shorter than the call that runs it.
#[test]
fn inner_waits_are_shorter_than_the_call() {
    assert!(RESOLVE_WAIT < CALL_BUDGET && RELAY_WAIT < CALL_BUDGET);
    assert!(CALL_BUDGET < Duration::from_secs(60));
}

#[tokio::test(start_paused = true)]
async fn expired_status_budget_preserves_queue_receipt_without_lookup() {
    let start = tokio::time::Instant::now();
    let deadline = start + STATUS_WAIT;
    let queued = json!({"deliveryId": "d1", "status": "queued"});
    tokio::time::advance(STATUS_WAIT).await;

    let called = std::cell::Cell::new(false);
    let status = status_before(queued.clone(), deadline, true, |_| {
        called.set(true);
        std::future::ready(Ok(Value::Null))
    })
    .await;
    assert!(!called.get());
    assert_eq!(status, queued);
}

#[tokio::test(start_paused = true)]
async fn status_wait_uses_remaining_budget_after_queueing() {
    let start = tokio::time::Instant::now();
    let deadline = start + Duration::from_secs(5);
    let queued = json!({"deliveryId": "d1", "status": "queued"});
    tokio::time::advance(Duration::from_secs(3)).await;

    let status = status_before(queued.clone(), deadline, true, |ask| async move {
        assert_eq!(ask, json!({"deliveryId": "d1", "waitMs": 2000}));
        std::future::pending::<Result<Value>>().await
    })
    .await;
    assert_eq!(status, queued);
    assert_eq!(tokio::time::Instant::now(), deadline);
}

#[tokio::test(start_paused = true)]
async fn status_peek_does_not_wait_for_delivery_and_can_refresh_receipt() {
    let deadline = tokio::time::Instant::now() + STATUS_WAIT;
    let queued = json!({"deliveryId": "d1", "status": "queued"});
    let delivered = json!({"deliveryId": "d1", "status": "delivered"});
    let status = status_before(queued, deadline, false, |ask| {
        assert_eq!(ask, json!({"deliveryId": "d1", "waitMs": 0}));
        std::future::ready(Ok(delivered.clone()))
    })
    .await;
    assert_eq!(status, delivered);
}

#[tokio::test(start_paused = true)]
async fn recipient_resolution_is_capped_by_the_remaining_call_budget() {
    let start = tokio::time::Instant::now();
    let call_end = start + CALL_BUDGET;
    assert_eq!(resolve_deadline(call_end), start + RESOLVE_WAIT);
    tokio::time::advance(CALL_BUDGET - Duration::from_secs(3)).await;
    assert_eq!(resolve_deadline(call_end), call_end);
}

#[tokio::test(start_paused = true)]
async fn preparation_times_out_with_the_phase_and_skips_expired_work() {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    let error = prepare_before(
        deadline,
        "tag expansion",
        std::future::pending::<Result<(), String>>(),
    )
    .await
    .unwrap_err();
    assert_eq!(error, "send budget expired during tag expansion");
    let polled = std::cell::Cell::new(false);
    let error = prepare_before(deadline, "message preparation", async {
        polled.set(true);
        Ok(())
    })
    .await
    .unwrap_err();
    assert!(!polled.get());
    assert_eq!(error, "send budget expired before message preparation");
}
