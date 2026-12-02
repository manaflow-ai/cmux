use super::*;

const GIB: i64 = 1 << 30;

fn sizes(floor: i64, needed: i64) -> Sizes {
    Sizes {
        floor: Some(floor),
        needed: Some(needed),
        max_disk: 256 * GIB as u64,
        disk_limit: false,
    }
}

#[test]
fn disk_rounds_up_to_steps_and_caps() {
    assert_eq!(disk_mb(-5, u64::MAX), 0);
    assert_eq!(disk_mb(0, u64::MAX), 0);
    assert_eq!(disk_mb(1, u64::MAX), 4096);
    assert_eq!(disk_mb(4 * GIB, u64::MAX), 4096);
    assert_eq!(disk_mb(4 * GIB + 1, u64::MAX), 8192);
    assert_eq!(disk_mb(300 * GIB, 256 * GIB as u64), 256 * 1024);
}

#[test]
fn unknown_sizes_do_not_grow() {
    assert_eq!(start(&Sizes { max_disk: 1, ..Sizes::default() }), Next::NotGrown);
    assert_eq!(start(&Sizes { floor: Some(1), max_disk: 1, ..Sizes::default() }), Next::NotGrown);
}

#[test]
fn past_every_plan() {
    assert_eq!(start(&sizes(257 * GIB, 300 * GIB)), Next::PastPlan { size: "2xl".into() });
}

#[test]
fn grows_to_needed() {
    assert_eq!(
        start(&sizes(20 * GIB, 30 * GIB)),
        Next::Resize { disk_mb: 32 * 1024, over_included_mb: None }
    );
    assert_eq!(after(&sizes(20 * GIB, 30 * GIB), &Answer::Done, false), Next::Grown);
}

#[test]
fn locked_retries_at_the_plan_disk() {
    let s = sizes(100 * GIB, 150 * GIB);
    let locked = Answer::Locked { plan_max: Some("lg".into()), largest: Some(128 * GIB as u64) };
    assert_eq!(
        after(&s, &locked, false),
        Next::Resize { disk_mb: 128 * 1024, over_included_mb: None }
    );
    assert_eq!(after(&s, &Answer::Done, true), Next::Grown);
    assert_eq!(after(&s, &locked, true), Next::PastPlan { size: "lg".into() });
    assert_eq!(after(&s, &Answer::Failed, true), Next::NotGrown);
}

#[test]
fn locked_floor_past_plan() {
    let locked = Answer::Locked { plan_max: Some("lg".into()), largest: Some(128 * GIB as u64) };
    assert_eq!(
        after(&sizes(130 * GIB, 195 * GIB), &locked, false),
        Next::PastPlan { size: "lg".into() }
    );
}

#[test]
fn locked_without_plan_or_other_errors() {
    let s = sizes(20 * GIB, 30 * GIB);
    assert_eq!(after(&s, &Answer::Locked { plan_max: None, largest: None }, false), Next::NotGrown);
    assert_eq!(
        after(&s, &Answer::Locked { plan_max: Some("lg".into()), largest: None }, false),
        Next::NotGrown
    );
    assert_eq!(after(&s, &Answer::Failed, false), Next::NotGrown);
}

fn limited(floor: i64, needed: i64) -> Sizes {
    Sizes { disk_limit: true, ..sizes(floor, needed) }
}

#[test]
fn disk_limit_is_off_by_default_and_the_wire_is_unchanged() {
    let s: Sizes = serde_json::from_str(r#"{"floor":1,"needed":2,"maxDisk":3}"#).unwrap();
    assert!(!s.disk_limit);
    assert_eq!(
        start(&sizes(100 * GIB, 150 * GIB)),
        Next::Resize { disk_mb: 152 * 1024, over_included_mb: None }
    );
    let wire = serde_json::to_value(start(&sizes(20 * GIB, 30 * GIB))).unwrap();
    assert_eq!(wire, serde_json::json!({"do": "resize", "diskMb": 32 * 1024}));
}

#[test]
fn disk_limit_caps_the_grow_at_64_gib_and_says_how_far_past_included() {
    assert_eq!(
        start(&limited(40 * GIB, 150 * GIB)),
        Next::Resize { disk_mb: 64 * 1024, over_included_mb: Some(44 * 1024) }
    );
    assert_eq!(
        start(&limited(10 * GIB, 30 * GIB)),
        Next::Resize { disk_mb: 32 * 1024, over_included_mb: Some(12 * 1024) }
    );
    assert_eq!(
        start(&limited(4 * GIB, 8 * GIB)),
        Next::Resize { disk_mb: 8 * 1024, over_included_mb: None }
    );
    let wire = serde_json::to_value(start(&limited(10 * GIB, 30 * GIB))).unwrap();
    assert_eq!(wire["overIncludedMb"], 12 * 1024);
}

#[test]
fn disk_limit_refuses_a_chat_past_the_cap() {
    let past = Next::PastLimit { cap_bytes: 64 << 30 };
    assert_eq!(start(&limited(65 * GIB, 80 * GIB)), past);
    let locked = Answer::Locked { plan_max: Some("lg".into()), largest: Some(128 * GIB as u64) };
    assert_eq!(after(&limited(100 * GIB, 120 * GIB), &locked, false), past);
    assert_eq!(
        after(&limited(30 * GIB, 120 * GIB), &locked, false),
        Next::Resize { disk_mb: 64 * 1024, over_included_mb: Some(44 * 1024) }
    );
    assert_eq!(
        start(&sizes(65 * GIB, 80 * GIB)),
        Next::Resize { disk_mb: 80 * 1024, over_included_mb: None }
    );
}
