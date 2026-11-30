use super::*;

#[test]
fn settings_list_human_table_keeps_values_and_defaults() {
    let rows =
        json!([{"key":"sidebar.side", "value":"right", "default":"left", "customized":true}]);
    assert_eq!(
        human_rows(&rows),
        json!([{"key":"sidebar.side", "value":"right", "default":"left"}])
    );
}

#[test]
fn local_share_is_clamped_before_it_is_sent_and_other_keys_pass() {
    assert_eq!(clamp_value("autocloud.localShare", json!(150)).unwrap(), json!(99));
    assert_eq!(clamp_value("autocloud.localShare", json!(0)).unwrap(), json!(1));
    assert_eq!(clamp_value("autocloud.localShare", json!("40%")).unwrap(), json!(40));
    assert_eq!(clamp_value("autocloud.localShare", json!(33.4)).unwrap(), json!(33));
    let refused = clamp_value("autocloud.localShare", json!("lots")).unwrap_err();
    assert!(refused.0.contains("1 to 99"), "{}", refused.0);
    assert_eq!(clamp_value("sidebar.side", json!(150)).unwrap(), json!(150));
}
