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
    let on_bad =
        State { applied_commit: Some(bad_commit), applied_committed_at: 2_000, ..State::default() };
    let Decision::Update(plan) = decide(&paths, &on_bad, &back, TARGET).unwrap() else {
        panic!("a machine on the bad build stays there")
    };
    assert_eq!((plan.from, plan.to), (2, 3));
    assert_eq!(plan.replacements(), vec![(bad_tui, OLD_TUI.to_owned())]);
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

/// A new machine the channel leaves on its image's build says so as every later check
/// does, never as a failed update, at both of its first steps.
#[cfg(target_os = "linux")]
#[test]
fn a_new_machine_the_channel_leaves_on_its_image_reports_no_failure() {
    let new = "a".repeat(64);
    let held = staged(json!({"pct": 0}), &[]);
    let all: Payload = serde_json::from_value(payload_json(&new, OLD_HOOK)).unwrap();
    for (payload, outcome, reason, first_reason) in [
        (held, "held", Some("rollout"), "rollout"),
        (all.clone(), "older", None, "older"),
        (all, "rolled-back-before", None, "rolled-back"),
    ] {
        for restored in [false, true] {
            let dir = tempfile::tempdir().unwrap();
            let paths = image(dir.path());
            with_host_id(&paths, crate::config::MACHINE_ID_FILE, "machine-a");
            let mut state = load_state(&paths);
            state.applied_committed_at =
                if outcome == "older" { payload.committed_at + 1 } else { 0 };
            if outcome == "rolled-back-before" {
                state.rolled_back.push(new.clone());
            }
            save_state(&paths, &state).unwrap();
            let mut io = FirstIo::serving(payload.clone(), Vec::new());
            let deadline = std::time::Instant::now() + first_ready::RESTORE_BOUND;
            let first = if restored {
                first_ready::after_restore(
                    &paths,
                    TARGET,
                    deadline,
                    &mut io,
                    || Ok(()),
                    || panic!("{outcome}: restarted"),
                )
            } else {
                first_ready::before_ready(&paths, TARGET, deadline, &mut io)
            };
            if restored {
                role::save_outcome(&paths, &first.outcome().unwrap(), "");
            }
            let report = look::report(&paths).unwrap();
            assert_eq!(report["outcome"], outcome, "restored {restored}: {report}");
            assert_eq!(report["reason"].as_str(), reason, "restored {restored}: {report}");
            assert_eq!(report["first_ready"]["outcome"], "on_image");
            assert_eq!(report["first_ready"]["reason"], first_reason);
            assert_eq!(store::current_generation(&paths).unwrap(), 1);
        }
    }
}

/// [`image`] whose cmux-tui carries `stamp` in its bytes.
fn stamped_image(dir: &std::path::Path, stamp: &str) -> Paths {
    let paths = image(dir);
    let program = paths.at(store::STORE_DIR).join(OLD_TUI).join("cmux-tui");
    fs::create_dir_all(program.parent().unwrap()).unwrap();
    fs::write(program, format!("ELF {stamp} rest")).unwrap();
    paths
}

/// An image can be newer than the channel's build (a staged rollout stands for hours). Such a
/// new machine is not moved back; a newer build of the channel still reaches it.
#[test]
fn a_new_machine_from_a_newer_image_is_not_moved_back() {
    let dir = tempfile::tempdir().unwrap();
    let paths = stamped_image(dir.path(), "acpmux-commit-time=2000;");
    let state = State::default();
    let at = |committed_at: u64| {
        let mut p = payload_json(&"a".repeat(64), OLD_HOOK);
        p["committed_at"] = json!(committed_at);
        decide(&paths, &state, &serde_json::from_value(p).unwrap(), TARGET).unwrap()
    };
    assert_eq!(at(1_999), Decision::Older);
    assert!(matches!(at(2_000), Decision::Update(_)));
    assert!(matches!(at(2_001), Decision::Update(_)));
    let pinned = |committed_at| Pinned {
        sha256: "a".repeat(64),
        size: 3,
        commit: COMMIT.to_owned(),
        committed_at,
    };
    assert_eq!(decide_pinned(&paths, &state, &pinned(1_999)).unwrap(), Decision::Older);
    let newer = decide_pinned(&paths, &state, &pinned(2_001)).unwrap();
    assert!(matches!(newer, Decision::Update(_)), "{newer:?}");
}

/// A build taken back is left for an older one also by a machine whose image brought it: the
/// image records no commit, so its bytes name it.
#[test]
fn a_new_machine_whose_image_is_taken_back_moves_to_the_older_build() {
    let dir = tempfile::tempdir().unwrap();
    let paths = stamped_image(dir.path(), "acpmux-commit-time=2000;");
    let zero = json!({"pct": 0, "rings": {"internal": {"pct": 0}}});
    let back = staged(zero.clone(), &[OLD_TUI]);
    assert!(back.committed_at < 2_000);
    let out = decide(&paths, &State::default(), &back, TARGET).unwrap();
    let Decision::Update(plan) = out else { panic!("expected the older build, got {out:?}") };
    assert_eq!(plan.committed_at, back.committed_at);
    // Another build taken back moves no machine that never had it.
    let other = staged(zero, &["f".repeat(64).as_str()]);
    let out = decide(&paths, &State::default(), &other, TARGET).unwrap();
    assert!(matches!(out, Decision::Staged(_)), "{out:?}");
}

/// An image whose program carries no commit time, or none that reads, updates as before.
#[test]
fn an_image_with_no_readable_commit_time_still_updates() {
    let all: Payload = serde_json::from_value(payload_json(&"a".repeat(64), OLD_HOOK)).unwrap();
    for stamp in ["", "acpmux-commit-time=0;", "acpmux-commit-time=;", "acpmux-commit-time=9x;"] {
        let dir = tempfile::tempdir().unwrap();
        let paths = stamped_image(dir.path(), stamp);
        let out = decide(&paths, &State::default(), &all, TARGET).unwrap();
        assert!(matches!(out, Decision::Update(_)), "{stamp:?}: {out:?}");
    }
    let dir = tempfile::tempdir().unwrap();
    let out = decide(&image(dir.path()), &State::default(), &all, TARGET).unwrap();
    assert!(matches!(out, Decision::Update(_)), "no program: {out:?}");
}
