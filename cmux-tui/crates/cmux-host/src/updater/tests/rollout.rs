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

/// The file scripts/cmux-next/cloud-machine-revoke.py publishes: the build before the bad one, both shares at 0, the bad
/// build on the list, a commit time one second past the bad build's.
#[test]
fn a_build_taken_back_is_left_once_and_never_taken_again() {
    let (bad_tui, bad_commit) = ("b".repeat(64), "f".repeat(40));
    let mut file = payload_json(OLD_TUI, OLD_HOOK);
    file["committed_at"] = json!(2_001);
    file["rollout"] = json!({"pct": 0, "rings": {"internal": {"pct": 0}}});
    file["revoked"] = json!([bad_commit, bad_tui]);
    file["held"] = json!(true);
    let back = channel::verify(&envelope(&file, "test"), &keys(), 5_000).unwrap();
    let mut bad_file = payload_json(&bad_tui, OLD_HOOK);
    bad_file["committed_at"] = json!(2_000);
    // Its commit is in its URLs too.
    let bad: Payload =
        serde_json::from_str(&bad_file.to_string().replace(COMMIT, &bad_commit)).unwrap();

    // A machine that took the bad build goes back to the build before it, which it still holds, at once.
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-a");
    store::build_profile(&paths, 1, 2, &[(OLD_TUI.to_owned(), bad_tui.clone())]).unwrap();
    store::flip(&paths, 2).unwrap();
    let on_bad = State {
        applied_commit: Some(bad_commit.clone()),
        applied_committed_at: 2_000,
        ..State::default()
    };
    let Decision::Update(plan) = decide(&paths, &on_bad, &back, TARGET).unwrap() else {
        panic!("a machine on the bad build stays there")
    };
    assert_eq!((plan.from, plan.to), (2, 3));
    assert_eq!(plan.replacements(), vec![(bad_tui.clone(), OLD_TUI.to_owned())]);
    store::build_profile(&paths, 2, 3, &plan.replacements()).unwrap();
    store::flip(&paths, 3).unwrap();
    let returned = State {
        applied_commit: Some(plan.commit.clone()),
        applied_committed_at: plan.committed_at,
        ..State::default()
    };
    // It settles there, and the bad build, offered to every machine again, is not taken.
    assert_eq!(decide(&paths, &returned, &back, TARGET).unwrap(), Decision::Current);
    assert_eq!(decide(&paths, &returned, &bad, TARGET).unwrap(), Decision::Older);

    // A machine whose image brought the bad build has applied nothing: its bytes are on the list.
    store::flip(&paths, 2).unwrap();
    let out = decide(&paths, &State::default(), &back, TARGET).unwrap();
    assert!(matches!(out, Decision::Update(_)), "{out:?}");

    // Machines on any other build stay where they are.
    let dir = tempfile::tempdir().unwrap();
    let paths = image(dir.path());
    with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-b");
    assert_eq!(decide(&paths, &State::default(), &back, TARGET).unwrap(), Decision::Current);
    store::build_profile(&paths, 1, 2, &[(OLD_TUI.to_owned(), "c".repeat(64))]).unwrap();
    store::flip(&paths, 2).unwrap();
    let out = decide(&paths, &State::default(), &back, TARGET).unwrap();
    assert!(matches!(out, Decision::Staged(_)), "{out:?}");
}
