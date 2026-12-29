use super::*;

#[test]
fn zone_json_matches_serde_dom_for_valid_and_invalid_inputs() {
    use chrono::{Offset as _, TimeZone as _};
    use chrono_tz::OffsetName as _;
    for (name, at_ms) in [
        ("UTC", 0.0),
        ("Asia/Tokyo", 0.0),
        ("America/New_York", 1_780_315_200_000.0),
        ("America/New_York", 1_768_478_400_000.0),
        ("Asia/Kolkata", 1_700_000_000_000.0),
        ("Pacific/Kiritimati", 1_700_000_000_000.0),
    ] {
        let tz = name.parse::<chrono_tz::Tz>().unwrap();
        let instant = chrono::DateTime::from_timestamp_millis(at_ms as i64).unwrap();
        let offset = tz.offset_from_utc_datetime(&instant.naive_utc());
        let expected = json!({
            "offsetMinutes": offset.fix().local_minus_utc() / 60,
            "abbreviation": offset.abbreviation().unwrap_or_default(),
        })
        .to_string();
        assert_eq!(zone_json(name, at_ms), expected, "mismatch for {name}");
    }
    let err_zone: Value = serde_json::from_str(&zone_json("Mars/Olympus", 0.0)).unwrap();
    assert!(err_zone["error"].as_str().unwrap().contains("Mars/Olympus"));
    let err_time: Value = serde_json::from_str(&zone_json("UTC", 1e300)).unwrap();
    assert!(err_time["error"].as_str().unwrap().contains("is not a time"));
}

#[test]
fn gesture_context_json_matches_serde_dom() {
    for gesture in [
        None,
        Some(""),
        Some("g_0123456789abcdef"),
        Some("has \"quotes\" and \\ backslash"),
        Some("line\nbreak\u{0000}and 日本語"),
    ] {
        let expected = json!({ "gesture": gesture }).to_string();
        assert_eq!(gesture_context_json(gesture), expected, "mismatch for {gesture:?}");
    }
}
