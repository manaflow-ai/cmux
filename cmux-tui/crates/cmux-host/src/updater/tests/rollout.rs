//! The staged rollout (RFD 0224 Phase 3): a channel's `pct`, its internal-first ring and revoked builds.

use super::*;

#[test]
fn a_machine_outside_the_staged_rollout_keeps_its_build_until_pct_covers_it() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-a");
    assert_eq!(host_id(&paths).as_deref(), Some("machine-a"));
    // The bound instance id wins over the machine id.
    with_host_id(&paths, crate::config::BOUND_INSTANCE_FILE, "instance-a");
    assert_eq!(host_id(&paths).as_deref(), Some("instance-a"));
    let bucket = cmux_rollout::bucket("instance-a", COMMIT);
    let state = State::default();
    let held = decide(&paths, &state, &staged(json!({"pct": bucket}), &[]), TARGET).unwrap();
    let Decision::Staged(why) = held else { panic!("expected staged, got {held:?}") };
    assert!(why.contains("staged rollout"), "{why}");
    let taken = decide(&paths, &state, &staged(json!({"pct": bucket + 1}), &[]), TARGET).unwrap();
    assert!(matches!(taken, Decision::Update(_)), "{taken:?}");
    // No rollout field: every machine.
    let mut plain = payload_json(&"a".repeat(64), OLD_HOOK);
    plain.as_object_mut().unwrap().remove("rollout");
    let plain: Payload = serde_json::from_value(plain).unwrap();
    assert_eq!(plain.rollout, cmux_rollout::Rollout::FULL);
    assert!(plain.revoked.is_empty());
    assert!(matches!(decide(&paths, &state, &plain, TARGET).unwrap(), Decision::Update(_)));
}

#[test]
fn an_internal_machine_takes_the_internal_share_before_customers_leave_zero() {
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::BOUND_INSTANCE_FILE, "instance-a");
    let state = State::default();
    let first = staged(json!({"pct": 0, "rings": {"internal": {"pct": 100}}}), &[]);
    // No ring file: a customer, held at the customer share.
    assert_eq!(rollout_ring(&paths), cmux_rollout::Ring::Customer);
    let held = decide(&paths, &state, &first, TARGET).unwrap();
    assert!(matches!(held, Decision::Staged(_)), "{held:?}");
    // The platform marks the machine internal: it reads the internal share.
    with_host_id(&paths, cmux_rollout::RING_FILE, "internal");
    assert_eq!(rollout_ring(&paths), cmux_rollout::Ring::Internal);
    let taken = decide(&paths, &state, &first, TARGET).unwrap();
    assert!(matches!(taken, Decision::Update(_)), "{taken:?}");
    // A one-ring file reads `pct` on an internal machine too.
    let one = decide(&paths, &state, &staged(json!({"pct": 0}), &[]), TARGET).unwrap();
    assert!(matches!(one, Decision::Staged(_)), "{one:?}");
    // Unknown text is a customer.
    with_host_id(&paths, cmux_rollout::RING_FILE, "canary");
    assert!(matches!(decide(&paths, &state, &first, TARGET).unwrap(), Decision::Staged(_)));
}
