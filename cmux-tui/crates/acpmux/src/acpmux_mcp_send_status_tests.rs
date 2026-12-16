use super::*;

#[tokio::test(start_paused = true)]
async fn a_silent_send_status_lookup_returns_unknown_with_its_delivery_id() {
    let start = tokio::time::Instant::now();
    let result = call_with("sender", &json!({"deliveryId": "d1"}), |params| {
        assert_eq!(params, json!({"deliveryId": "d1"}));
        std::future::pending::<anyhow::Result<Value>>()
    })
    .await;
    assert_eq!(result["isError"], true);
    let text = result.pointer("/content/0/text").and_then(Value::as_str).unwrap_or_default();
    assert!(text.contains("delivery d1"), "{result}");
    assert!(text.contains("delivery state is unknown"), "{result}");
    assert!(text.contains("Retry the status check before resending"), "{result}");
    assert_eq!(tokio::time::Instant::now(), start + READ_TIMEOUT);
}

#[tokio::test(start_paused = true)]
async fn a_silent_send_status_list_has_the_same_read_bound() {
    let start = tokio::time::Instant::now();
    let result = call_with("sender", &json!({}), |params| {
        assert_eq!(params, json!({"list": true, "caller": "sender", "limit": 20}));
        std::future::pending::<anyhow::Result<Value>>()
    })
    .await;
    assert_eq!(result["isError"], true);
    let text = result.pointer("/content/0/text").and_then(Value::as_str).unwrap_or_default();
    assert!(text.contains("sent-message list"), "{result}");
    assert_eq!(tokio::time::Instant::now(), start + READ_TIMEOUT);
}

#[tokio::test]
async fn send_status_preserves_a_successful_receipt_and_daemon_error() {
    let receipt = json!({"deliveryId": "d1", "target": "lane", "status": "delivered"});
    let result = call_with("sender", &json!({"deliveryId": "d1"}), |_| {
        std::future::ready(Ok(receipt.clone()))
    })
    .await;
    assert_eq!(result["isError"], false);
    assert_eq!(result["structuredContent"], receipt);

    let result = call_with("sender", &json!({"deliveryId": "d1"}), |_| {
        std::future::ready(Err(anyhow::anyhow!("unknown delivery")))
    })
    .await;
    assert_eq!(result["isError"], true);
    let text = result.pointer("/content/0/text").and_then(Value::as_str).unwrap_or_default();
    assert_eq!(text, "unknown delivery");
}
