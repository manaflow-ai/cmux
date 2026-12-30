use super::*;
use crate::folders::FolderRow;
use crate::residency::Residency;
use serde_json::json;

#[test]
fn json_str_len_matches_serde_json_for_all_ascii_and_utf8() {
    for b in 0u8..=127u8 {
        let s = (b as char).to_string();
        assert_eq!(
            json_len::json_str_len(&s),
            serde_json::to_vec(&s).unwrap().len(),
            "mismatch for ascii byte 0x{b:02x}"
        );
    }
    let samples = [
        "",
        "a",
        "plain ascii string longer than 8 bytes for SWAR chunks",
        "quotes \" and \\ slashes / and tabs\tand newlines\r\n",
        "\x00\x01\x07\x08\x0b\x0c\x0e\x1f",
        "0123456\"89abcdef\\ghijklm\x00nopqrst\x1f",
        "日本語と絵文字🚀✨ and \u{2028}\u{2029} separators",
        &"x".repeat(256),
        &"\x01".repeat(64),
    ];
    for sample in samples {
        assert_eq!(
            json_len::json_str_len(sample),
            serde_json::to_vec(sample).unwrap().len(),
            "mismatch for sample: {sample:?}"
        );
    }
}

#[test]
fn dec_len_matches_formatting_at_power_boundaries() {
    let u64_vals = [
        0,
        1,
        9,
        10,
        99,
        100,
        999,
        1_000,
        999_999,
        1_000_000,
        u32::MAX as u64,
        10_000_000_000_000_000_000,
        u64::MAX,
    ];
    for v in u64_vals {
        assert_eq!(json_len::u64_dec_len(v), v.to_string().len(), "u64 {v}");
    }
    for v in [0, 1, 9, 10, 99, 100, 999, 1_000, 999_999_999, 1_000_000_000, u32::MAX] {
        assert_eq!(json_len::u32_dec_len(v), v.to_string().len(), "u32 {v}");
    }
}

#[test]
fn summary_text_and_folder_row_encoded_len_match_serde_json_exactly() {
    let mut base = Summary::new("chat-1");
    base.title = "Investigate \"quotes\" \\ \x07 and 🚀".to_owned();
    base.harness = "codex".to_owned();
    base.state = "running".to_owned();
    base.last_activity = 1_735_400_123_456;
    base.unread = 42;
    base.origin = "peer-1".to_owned();

    let raw_peer =
        RawValue::from_string(r#" { "kind" : "remote" , "n" : 7 } "#.to_owned()).unwrap();
    let raw_extra =
        RawValue::from_string(r#"{"residency":{"v":1,"resident":true}}"#.to_owned()).unwrap();

    for archived in [false, true] {
        for pinned in [false, true] {
            for has_ws in [false, true] {
                for has_peer in [false, true] {
                    for has_parent in [false, true] {
                        for has_fork in [false, true] {
                            for has_folder in [false, true] {
                                let mut s = base.clone();
                                s.archived = archived;
                                s.pinned = pinned;
                                s.workspace = has_ws.then(|| "/ws/a\"b\\c".to_owned());
                                s.peer_form = has_peer.then(|| raw_peer.to_owned());
                                s.parent = has_parent.then(|| RowKey::new("peer-1", "parent-0"));
                                s.fork_of = has_fork.then(|| ForkOf {
                                    key: RowKey::new("peer-1", "fork-0"),
                                    seq: 987_654_321,
                                });
                                s.folder = has_folder.then(|| "/repo/sub\tfolder".to_owned());
                                s.extra = raw_extra.to_owned();

                                assert_eq!(
                                    s.encoded_len(),
                                    serde_json::to_vec(&s).unwrap().len(),
                                    "Summary::encoded_len mismatch"
                                );
                                assert_eq!(
                                    text::text_len(&s),
                                    serde_json::to_vec(&text::text(&s)).unwrap().len(),
                                    "text_len mismatch"
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    let row = FolderRow {
        origin: Arc::from("peer\"1"),
        folder: Arc::from("/path/to/repo\nline"),
        newest: RowKey::new("peer\"1", "chat\x01id"),
        at: u64::MAX,
        count: u32::MAX,
    };
    assert_eq!(row.encoded_len(), serde_json::to_vec(&row).unwrap().len());
}

#[test]
fn bounded_and_prepare_enforce_budget_and_utf8_boundaries() {
    let mut s = Summary::new("chat-ctrl");
    s.title = "\x01".repeat(300);
    s.harness = "\x02".repeat(300);
    s.state = "\x03".repeat(300);
    s.workspace = Some("\x04".repeat(300));
    s.extra = RawValue::from_string(format!(r#"{{"blob":"{}"}}"#, "z".repeat(4000))).unwrap();
    s.folder = Some("f".repeat(1025));

    let prepared = s.prepare().expect("prepare should shrink into budget");
    assert!(prepared.folder.is_none());
    assert_eq!(prepared.extra.get(), "{}");
    assert!(prepared.title.len() <= MAX_TITLE_BYTES);
    assert!(serde_json::to_vec(&text::text(&prepared)).unwrap().len() <= MAX_SUMMARY_BYTES);
    assert!(prepared.validate().is_ok());

    let mut u = Summary::new("chat-utf8");
    u.title = "🚀".repeat(80);
    let bounded = u.bounded();
    assert_eq!(bounded.title.len(), 256);
    assert!(bounded.title.chars().all(|c| c == '🚀'));
}

#[test]
fn listed_under_and_filter_match_parity() {
    let mut parent = Summary::new("p1");
    parent.origin = "local".to_owned();
    let mut child = Summary::new("c1");
    child.origin = "local".to_owned();
    child.parent = Some(RowKey::new("local", "p1"));
    child.folder = Some("/work/app".to_owned());

    assert!(Summary::listed_under(&child, Some(&parent)));
    assert!(!Summary::listed_under(&parent, Some(&parent)));
    assert!(!Summary::listed_under(&child, None));

    let mut archived_parent = parent.clone();
    archived_parent.archived = true;
    assert!(!Summary::listed_under(&child, Some(&archived_parent)));

    let mut nested_parent = parent.clone();
    nested_parent.parent = Some(RowKey::new("local", "root"));
    assert!(!Summary::listed_under(&child, Some(&nested_parent)));

    let filter = ListFilter::folder(FolderKey::new("local", "/work/app"));
    assert!(filter.matches(&child));
    assert!(!filter.matches(&parent));

    let wrong_origin = ListFilter::folder(FolderKey::new("remote", "/work/app"));
    assert!(!wrong_origin.matches(&child));
}

#[test]
fn residency_of_matches_serde_from_value_across_edge_cases() {
    let cases = [
        json!(null),
        json!(123),
        json!("bad"),
        json!([]),
        json!({}),
        json!({"v": 0}),
        json!({"v": -1}),
        json!({"v": 1.0}),
        json!({"v": "1"}),
        json!({"v": (u32::MAX as u64) + 1}),
        json!({"v": 1}),
        json!({"v": 1, "resident": true, "busy": false}),
        json!({"v": 1, "resident": null}),
        json!({"v": 1, "busy": "yes"}),
        json!({"v": 1, "hibernatedAt": null}),
        json!({"v": 1, "hibernatedAt": 1_700_000_000_000u64}),
        json!({"v": 1, "hibernatedAt": -5}),
        json!({"v": 1, "policy": null}),
        json!({"v": 1, "policy": {}}),
        json!({"v": 1, "policy": {"name": "static", "idleSecs": null}}),
        json!({"v": 1, "policy": {"name": null}}),
        json!({"v": 1, "policy": {"name": "adaptive-v1", "idleSecs": 900, "extra": [1, 2, 3]}}),
        json!({"v": 1, "policy": {"name": "adaptive-v1", "idleSecs": "900"}}),
        json!({"v": 1, "policy": "not-an-object"}),
    ];
    for case in &cases {
        let expected: Option<Residency> =
            serde_json::from_value::<Residency>(case.clone()).ok().filter(|r| r.v >= 1);
        assert_eq!(Residency::of(Some(case)), expected, "case: {case}");
    }
}

#[test]
fn truncating_oversized_field_releases_excess_capacity() {
    let mut s = Summary::new("chat-huge");
    s.title = "a".repeat(64 * 1024);
    let bounded = s.bounded();
    assert_eq!(bounded.title.len(), MAX_TITLE_BYTES);
    assert!(
        bounded.title.capacity() <= MAX_TITLE_BYTES * 2,
        "retained oversized capacity: {}",
        bounded.title.capacity()
    );
}
