use super::*;

fn header() -> SeedHeader {
    SeedHeader {
        format: SEED_FORMAT,
        session_id: "s1".into(),
        protocol_version: 1,
        rows: 40,
        bytes: 80_000,
        anchor_row_id: "r12".into(),
        anchor_in_rows: true,
        saved_at_ms: 1,
    }
}

#[test]
fn a_matching_seed_draws() {
    assert_eq!(seed_use(&header(), "s1", 1), SeedUse::Draw);
}

#[test]
fn a_seed_with_no_anchor_draws_at_its_rows() {
    let h = SeedHeader { anchor_row_id: String::new(), anchor_in_rows: false, ..header() };
    assert_eq!(seed_use(&h, "s1", 1), SeedUse::Draw);
}

#[test]
fn each_mismatch_is_named() {
    use SeedRefusal::*;
    let cases = [
        (SeedHeader { format: 0, ..header() }, Format),
        (SeedHeader { session_id: "s2".into(), ..header() }, OtherSession),
        (SeedHeader { session_id: String::new(), ..header() }, OtherSession),
        (SeedHeader { protocol_version: 2, ..header() }, Protocol),
        (SeedHeader { rows: 0, ..header() }, Empty),
        (SeedHeader { bytes: MAX_SEED_BYTES + 1, ..header() }, TooLarge),
        (SeedHeader { anchor_in_rows: false, ..header() }, AnchorMissing),
    ];
    for (h, why) in cases {
        assert_eq!(seed_use(&h, "s1", 1), SeedUse::Refuse(why), "{h:?}");
    }
}

#[test]
fn the_verdict_crosses_as_tagged_json() {
    assert_eq!(serde_json::to_string(&SeedUse::Draw).unwrap(), r#"{"use":"draw"}"#);
    assert_eq!(
        serde_json::to_string(&SeedUse::Refuse(SeedRefusal::OtherSession)).unwrap(),
        r#"{"use":"refuse","why":"other_session"}"#
    );
}

#[test]
fn an_unknown_header_field_still_reads() {
    let h: SeedHeader = serde_json::from_str(
        r#"{"format":1,"session_id":"s1","protocol_version":1,"rows":3,"later":true}"#,
    )
    .unwrap();
    assert_eq!(seed_use(&h, "s1", 1), SeedUse::Draw);
}
