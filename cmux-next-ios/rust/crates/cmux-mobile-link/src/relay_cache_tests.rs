use super::*;

#[test]
fn a_position_reads_as_a_number_or_a_digit_string() {
    let p: WirePosition = serde_json::from_str(r#"{"epoch": 3, "seq": "18446744073709551615"}"#).unwrap();
    assert_eq!(p.0, Position { epoch: 3, seq: u64::MAX });
    assert!(serde_json::from_str::<WirePosition>(r#"{"epoch": "-1", "seq": 0}"#).is_err());
    assert!(serde_json::from_str::<WirePosition>(r#"{"epoch": "", "seq": 0}"#).is_err());
    assert_eq!(
        serde_json::to_string(&WirePosition(Position { epoch: 1, seq: 2 })).unwrap(),
        r#"{"epoch":1,"seq":2}"#
    );
}

#[test]
fn a_stream_with_a_slash_is_escaped_in_the_query() {
    assert_eq!(encode_query("chat/abc-1.x_y"), "chat%2Fabc-1.x_y");
}

#[tokio::test]
async fn off_by_default_sends_nothing() {
    // Port 9 on loopback: a request would fail with Http, not Off.
    let cache =
        RelayCache::new(ApiClient::new("http://127.0.0.1:9", "t"), "phone", RelayCacheConfig::default());
    assert!(matches!(cache.snapshot("mac", "s").await, Err(RelayCacheError::Off)));
    assert!(matches!(cache.put_snapshot("phone", "s", vec![1]).await, Err(RelayCacheError::Off)));
    assert!(matches!(cache.ack("mac", "s", Position { epoch: 0, seq: 0 }).await, Err(RelayCacheError::Off)));
}
