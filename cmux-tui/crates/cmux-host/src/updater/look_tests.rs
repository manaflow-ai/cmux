use super::*;
use serde_json::json;

const T: u64 = 1_794_600_000_000;
const A: &str = "0123456789abcdef0123456789abcdef01234567";
const B: &str = "abcdef0123456789abcdef0123456789abcdef01";

// The lead (2026-11-13): "machine id and updater outcome (seen, held with
// reason, busy with reason, swapped) in sawBuild, so the slow mode gets
// read instead of inferred."
#[test]
fn a_run_keeps_when_it_saw_the_build_and_its_last_wait_past_the_swap() {
    let l = Look::next(None, Seen::Current, T, None);
    assert_eq!(l.to_json(), json!({"outcome": "current", "at": T}));
    let l = Look::next(Some(l), Seen::Busy("turn".into()), T + 15_000, Some(A));
    let l = Look::next(Some(l), Seen::Failed("download"), T + 30_000, None);
    let l = Look::next(Some(l), Seen::Held("connect-hold".into()), T + 45_000, Some(A));
    assert_eq!(
        l.to_json(),
        json!({"outcome": "held", "reason": "connect-hold", "at": T + 45_000,
               "offered_commit": A, "seen_at": T + 15_000, "waited": "held:connect-hold"})
    );
    let l = Look::next(Some(l), Seen::Swapped(A.into()), T + 60_000, None);
    let l = Look::next(Some(l), Seen::Current, T + 90_000, None);
    assert_eq!(
        l.to_json(),
        json!({"outcome": "current", "at": T + 90_000, "offered_commit": A, "seen_at": T + 15_000,
               "waited": "held:connect-hold",
               "swapped": {"commit": "0123456789ab", "at": T + 60_000}})
    );
    // The next build's run starts anew: its own seen_at, no wait yet.
    let l = Look::next(Some(l), Seen::Swapped("ba9876543210ff".into()), T + 120_000, None);
    assert_eq!(l.seen_at, Some(T + 120_000));
    assert_eq!(l.waited, None);
    assert_eq!(
        l.swapped,
        Some(Swap { commit: "ba9876543210".into(), at: T + 120_000, turns_lost: None })
    );
}

#[test]
fn a_busy_check_reports_what_held_it_never_the_session_names() {
    let s = |items: &[&str]| busy_seen(&items.iter().map(|i| i.to_string()).collect::<Vec<_>>());
    assert_eq!(s(&["connect hold, 90 s left"]), Seen::Held("connect-hold".into()));
    assert_eq!(s(&["alice's secret chat"]), Seen::Busy("turn".into()));
    assert_eq!(
        s(&["fix the build", "1 carrier session(s) attached, held at most 600 s more"]),
        Seen::Busy("carrier+turn".into())
    );
    assert_eq!(
        s(&["carrier sessions unknown (no answer within 2 s inside the gate)"]),
        Seen::Busy("carrier".into())
    );
    assert_eq!(s(&["acpmux ls is unreadable"]), Seen::Busy("unread".into()));
    assert_eq!(
        s(&["no acpmux daemon answered, its unit is Some(\"activating\")"]),
        Seen::Busy("unread".into())
    );
    let l = Look::next(None, s(&["alice's secret chat"]), T, Some(A));
    assert!(!l.to_json().to_string().contains("alice"));
}

#[test]
fn a_new_rollout_offer_starts_its_own_wait() {
    let first = Look::next(None, Seen::Held("connect-hold".into()), T, Some(A));
    let second = Look::next(Some(first.clone()), Seen::Held("rollout".into()), T + 10_000, Some(B));
    let swapped = Look::with_pending(Some(second), B, T + 20_000);
    assert_eq!(swapped.offered_commit.as_deref(), Some(B));
    assert_eq!(swapped.seen_at, Some(T + 10_000));
    assert_eq!(swapped.waited.as_deref(), Some("held:rollout"));

    let swapped = Look::with_pending(Some(first), B, T + 20_000);
    assert_eq!(swapped.offered_commit.as_deref(), Some(B));
    assert_eq!(swapped.seen_at, Some(T + 20_000));
    assert_eq!(swapped.waited, None);
}

#[test]
fn an_offerless_failure_does_not_reopen_a_withdrawn_rollout_offer() {
    let held = Look::next(None, Seen::Held("rollout".into()), T, Some(A));
    let current = Look::next(Some(held), Seen::Current, T + 1, None);
    let failed = Look::next(Some(current), Seen::Failed("channel-read"), T + 2, None);
    let swapped = Look::with_pending(Some(failed), A, T + 3);
    assert_eq!(swapped.offered_commit.as_deref(), Some(A));
    assert_eq!(swapped.seen_at, Some(T + 3));
    assert_eq!(swapped.waited, None);
}

#[test]
fn a_swap_reconstructed_from_a_pending_record_keeps_its_wait_after_current() {
    let held = Look::next(None, Seen::Held("rollout".into()), T + 50, Some(A));
    let swapped = Look::with_pending(Some(held), A, T);
    let current = Look::next(Some(swapped), Seen::Current, T + 1000, None);
    assert_eq!(current.offered_commit.as_deref(), Some(A));
    assert_eq!(current.seen_at, Some(T + 50));
    assert_eq!(current.waited.as_deref(), Some("held:rollout"));
}

#[test]
fn a_pending_swap_does_not_attribute_a_legacy_wait_to_its_build() {
    let legacy = serde_json::from_value(json!({
        "outcome": "held", "reason": "rollout", "at": T, "seen_at": T, "waited": "held:rollout"
    }))
    .unwrap();
    let swapped = Look::with_pending(Some(legacy), B, T + 20_000);
    assert_eq!(swapped.offered_commit.as_deref(), Some(B));
    assert_eq!(swapped.seen_at, Some(T + 20_000));
    assert_eq!(swapped.waited, None);
}

#[test]
fn a_pending_update_names_the_swap_its_check_did_not_save() {
    let busy = Look::next(None, Seen::Busy("turn".into()), T, Some(A));
    let l = Look::with_pending(Some(busy), A, T + 20_000);
    assert_eq!(l.outcome, "swapped");
    assert_eq!(l.seen_at, Some(T));
    assert_eq!(l.waited.as_deref(), Some("busy:turn"));
    assert_eq!(
        l.swapped,
        Some(Swap { commit: "0123456789ab".into(), at: T + 20_000, turns_lost: None })
    );
    // A look that saved the swap is kept as it is.
    let later = Look::next(Some(l), Seen::Failed("download"), T + 40_000, None);
    assert_eq!(Look::with_pending(Some(later.clone()), A, T + 20_000), later);
    // A machine whose updater never checked before the flip.
    assert_eq!(Look::with_pending(None, A, T).seen_at, Some(T));
}

#[test]
fn report_reads_the_state_and_the_pending_file() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    assert_eq!(report(&paths), None);
    let state = super::super::State {
        look: Some(Look::next(None, Seen::Busy("turn".into()), T, Some(A))),
        ..Default::default()
    };
    super::super::save_state(&paths, &state).unwrap();
    assert_eq!(
        report(&paths),
        Some(
            json!({"outcome": "busy", "reason": "turn", "at": T, "offered_commit": A, "seen_at": T, "waited": "busy:turn"})
        )
    );
    let pending = super::super::Pending {
        from: 1,
        to: 2,
        commit: A.into(),
        committed_at: 0,
        cmux_tui: String::new(),
        cmux_tui_hook: String::new(),
        old_cmux_tui: String::new(),
        started_at: T / 1000 + 20,
        turns_at_restart: Some(vec!["s1".into()]),
    };
    super::super::save_pending(&paths, &pending).unwrap();
    let block = report(&paths).unwrap();
    assert_eq!(block["outcome"], "swapped");
    assert_eq!(block["swapped"], json!({"commit": "0123456789ab", "at": T + 20_000}));
    // The key leaves the time out: the same outcome later makes no report.
    let mut moved = block.clone();
    moved["at"] = json!(T + 99_000);
    assert_eq!(report_key(&Some(block)), report_key(&Some(moved)));
}

// The lead (2026-11-15): "a build counts as arrived only when its first
// machine's updater block says outcome "updated" for that commit, with no
// rolled_back for it within 15 min". The census reads that from `settled`.
#[test]
fn a_flip_reports_whether_its_build_stayed_and_later_checks_keep_it() {
    // The flip's check did not live to save its swap: settling fills it in.
    let busy = Look::next(None, Seen::Busy("turn".into()), T, Some(A));
    let up = Look::settle(Some(busy), A, T + 5_000, Settle::Updated, T + 60_000);
    assert_eq!(
        up.swapped,
        Some(Swap { commit: A[..12].to_owned(), at: T + 5_000, turns_lost: None })
    );
    assert_eq!(
        up.to_json()["settled"],
        json!({"commit": &A[..12], "outcome": "updated", "at": T + 60_000})
    );
    // Every later check keeps it until the next flip settles.
    let later = Look::next(Some(up.clone()), Seen::Current, T + 120_000, None);
    assert_eq!(later.outcome, "current");
    assert_eq!(later.settled, up.settled);
    // A rollback names the build that never proved itself.
    let back = Look::settle(Some(later), A, T + 5_000, Settle::RolledBack, T + 600_000);
    assert_eq!(back.swapped, up.swapped, "the swap is not counted twice");
    assert_eq!(back.to_json()["settled"]["outcome"], "rolled_back");
    // No flip ended yet: no block, so an older census never reads one.
    assert!(Look::next(None, Seen::Current, T, None).to_json().get("settled").is_none());
}

#[test]
fn the_report_carries_the_settled_flip() {
    let dir = tempfile::tempdir().unwrap();
    let paths = Paths::new(dir.path());
    let state = super::super::State {
        look: Some(Look::settle(None, A, T, Settle::Updated, T + 30_000)),
        ..Default::default()
    };
    super::super::save_state(&paths, &state).unwrap();
    let report = report(&paths).unwrap();
    assert_eq!(report["settled"]["commit"], &A[..12]);
    assert_eq!(report["settled"]["outcome"], "updated");
}

#[test]
fn the_swap_carries_turns_lost_once_counted_and_only_for_its_own_build() {
    let up = Look::settle(None, A, T, Settle::Updated, T + 30_000);
    assert!(up.to_json()["swapped"].get("turns_lost").is_none(), "absent until counted");
    let counted = up.clone().with_turns_lost(A, Some(0));
    assert_eq!(counted.to_json()["swapped"]["turns_lost"], 0);
    // Later checks keep it with the swap.
    let later = Look::next(Some(counted.clone()), Seen::Current, T + 90_000, None);
    assert_eq!(later.swapped, counted.swapped);
    // Another build's count does not land on this swap.
    let other = up.clone().with_turns_lost("ffffffffffffffff", Some(3));
    assert_eq!(other.swapped, up.swapped);
    // The next flip starts uncounted.
    let next =
        Look::next(Some(counted), Seen::Swapped("fedcba9876543210".into()), T + 99_000, None);
    assert_eq!(next.swapped.unwrap().turns_lost, None);
}

// The lead (2026-11-29): "make the guest updater write its failing step to
// its state". A failed look names its step; the line itself never leaves.
#[test]
fn a_failed_check_names_its_step_and_no_text() {
    let l = Look::next(
        None,
        Seen::Failed(failed_step("the restart gate: connect hold, 299 s left")),
        T,
        None,
    );
    assert_eq!(l.to_json(), json!({"outcome": "failed", "reason": "restart-gate", "at": T}));
    let cases = [
        ("1048576 bytes free; the update needs 239540480 and room to spare", "disk-space"),
        ("downloading https://files.cmux.com/x: curl: (6) Could not resolve host", "download"),
        ("https://files.cmux.com/x is 3 bytes, not the channel's 4", "download"),
        ("the channel was not read in time: curl: (7) Failed to connect", "channel-read"),
        ("curl: (28) Connection timed out after 20001 milliseconds", "channel-read"),
        ("another update check runs", "lock"),
        ("the restart gate: a bind is in flight (its mark lapses in 9 s)", "restart-gate"),
        ("staged past the bound", "bound"),
        ("building profile 2: No space left on device", "profile"),
        ("recording the update: Permission denied", "record"),
        ("arming the guard: systemd-run did not run", "guard"),
        ("flipping to profile 2: busy", "flip"),
        ("the updater stopped", "stopped"),
        ("/var/lib/cmux/self-update/download: Read-only file system (os error 30)", "download-dir"),
        ("the channel's build is older than this one", "older"),
        ("something new", "other"),
    ];
    for (why, step) in cases {
        assert_eq!(failed_step(why), step, "{why}");
        // The platform's census takes it (cmux-platform Census.ts REASON_CODE).
        assert!(step.len() <= 40 && step.bytes().all(|b| b.is_ascii_lowercase() || b == b'-'));
    }
    // A later check that does not fail drops the step.
    let l = Look::next(Some(l), Seen::Current, T + 1, None);
    assert_eq!(l.reason, None);
}
