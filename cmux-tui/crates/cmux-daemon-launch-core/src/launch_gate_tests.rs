use super::*;

fn id(ino: u64) -> Option<FileIdentity> {
    Some(FileIdentity { dev: 1, ino, size: 100, mtime_ns: 7 })
}

#[test]
fn the_backoff_doubles_from_one_second_to_its_cap() {
    let schedule: Vec<u64> = (0..10).map(backoff_ms).collect();
    assert_eq!(
        schedule,
        vec![0, 1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 60_000, 60_000, 60_000]
    );
    assert_eq!(backoff_ms(u32::MAX), MAX_RETRY_MS);
}

#[test]
fn a_failed_launch_waits_out_its_backoff_however_often_it_is_asked() {
    let mut gate = Gate::default();
    assert_eq!(gate.admit(0, id(1)), Admit::Go);
    gate.end(100, Some(FailureClass::Transient), id(1));
    // An event-driven loop asks every 50 ms: each waits for the rest of the 1 s.
    for now in (150..1_100).step_by(50) {
        assert_eq!(gate.admit(now, id(1)), Admit::Wait { wait_ms: 1_100 - now });
    }
    assert_eq!(gate.admit(1_100, id(1)), Admit::Go);
    gate.end(1_200, Some(FailureClass::Transient), id(1));
    assert_eq!(gate.admit(1_300, id(1)), Admit::Wait { wait_ms: 1_900 });
    assert_eq!(gate.launches, 2);
}

#[test]
fn one_launch_per_socket_at_a_time() {
    let mut gate = Gate::default();
    assert_eq!(gate.admit(0, id(1)), Admit::Go);
    assert_eq!(gate.admit(1, id(1)), Admit::Join);
    assert_eq!(gate.admit(2, id(2)), Admit::Join);
    gate.end(10, None, id(1));
    assert_eq!(gate.admit(11, id(1)), Admit::Go);
    gate.abandon();
    assert_eq!(gate.admit(12, id(1)), Admit::Go);
}

#[test]
fn success_or_a_new_executable_resets_the_backoff() {
    let mut gate = Gate::default();
    for n in 0..6 {
        let now = n * 120_000;
        assert_eq!(gate.admit(now, id(1)), Admit::Go);
        gate.end(now, Some(FailureClass::Failed), id(1));
    }
    // The sixth failure in a row (at 600 s) waits 32 s.
    assert_eq!(gate.admit(600_001, id(1)), Admit::Wait { wait_ms: 31_999 });
    // The file changed: tried at once.
    assert_eq!(gate.admit(600_002, id(2)), Admit::Go);
    gate.end(600_003, None, id(2));
    assert_eq!(gate.failed_in_a_row, 0);
    assert_eq!(gate.failing_since_ms, None);
}

#[test]
fn an_untrusted_executable_is_tried_again_only_when_its_file_changes() {
    let mut gate = Gate::default();
    assert_eq!(gate.admit(0, id(1)), Admit::Go);
    gate.end(5, Some(FailureClass::Untrusted), id(1));
    // Hours of asking, the same file: never launched, never even timed.
    for now in (10..3_600_000).step_by(997) {
        assert_eq!(gate.admit(now, id(1)), Admit::Blocked);
    }
    assert_eq!(gate.launches, 1);
    // An unknown identity is not a change.
    assert_eq!(gate.admit(3_600_000, None), Admit::Blocked);
    assert_eq!(gate.admit(3_600_001, id(9)), Admit::Go);
}

#[test]
fn no_notice_while_a_daemon_answers_on_the_socket() {
    let mut gate = Gate::default();
    for class in [
        FailureClass::Failed,
        FailureClass::Untrusted,
        FailureClass::DiskFull,
        FailureClass::Transient,
    ] {
        gate.reset();
        for n in 0..10 {
            gate.admit(n * 60_000, id(1));
            gate.end(n * 60_000, Some(class), id(1));
        }
        assert_eq!(notice(&gate, 3_600_000, true), Notice::None, "{class:?}");
    }
}

#[test]
fn no_notice_while_retries_can_still_succeed() {
    let mut gate = Gate::default();
    // Transient failures never draw, however long they last.
    for n in 0..200 {
        let now = n * 60_000;
        gate.admit(now, id(1));
        gate.end(now, Some(FailureClass::Transient), id(1));
        assert_eq!(notice(&gate, now, false), Notice::None);
    }
    // Unknown failures: quiet for the first ones and for two minutes.
    let mut gate = Gate::default();
    gate.admit(0, id(1));
    gate.end(0, Some(FailureClass::Failed), id(1));
    assert_eq!(notice(&gate, 119_999, false), Notice::None);
    for now in [1_000, 3_000] {
        gate.admit(now, id(1));
        gate.end(now, Some(FailureClass::Failed), id(1));
    }
    assert_eq!(notice(&gate, 119_999, false), Notice::None);
    assert_eq!(notice(&gate, 120_000, false), Notice::Down);
    // An untrusted file: quiet inside the shared bound, then the person's reinstall.
    let mut gate = Gate::default();
    gate.admit(0, id(1));
    gate.end(0, Some(FailureClass::Untrusted), id(1));
    assert_eq!(notice(&gate, QUIET_MS - 1, false), Notice::None);
    assert_eq!(notice(&gate, QUIET_MS, false), Notice::Untrusted);
    // A full disk is the person's at once.
    let mut gate = Gate::default();
    gate.admit(0, id(1));
    gate.end(0, Some(FailureClass::DiskFull), id(1));
    assert_eq!(notice(&gate, 0, false), Notice::DiskFull);
}

#[test]
fn the_incidents_failures_classify_as_transient() {
    let different_state = r#"exit 1: {"code":"server.different_state","details":{},"message":"the session's running owner serves another state directory"}"#;
    assert_eq!(classify_ensure("launch_failed", different_state, false), FailureClass::Transient);
    let unavailable = r#"exit 3: {"code":"server.unavailable","details":{}}"#;
    assert_eq!(classify_ensure("launch_failed", unavailable, false), FailureClass::Transient);
    assert_eq!(classify_ensure("restore_timeout", "", false), FailureClass::Transient);
    assert_eq!(classify_ensure("launch_failed", different_state, true), FailureClass::DiskFull);
    assert_eq!(classify_ensure("launch_failed", "exit 101: panicked", false), FailureClass::Failed);
    assert_eq!(classify_acpmux("untrustedExecutable"), FailureClass::Untrusted);
    assert_eq!(classify_acpmux("exited"), FailureClass::Transient);
    assert_eq!(classify_acpmux("spawnFailed"), FailureClass::Failed);
}

/// The 2026-12-06 incident, driven through the gate: a launcher whose retry
/// loop is woken every 20 ms (socket changes, window focus, panes asking),
/// with its executable a real temp file swapped for an untrusted build and
/// then back. Launches per second stay bounded, no notice shows, and the
/// daemon is back within one tick of the trusted file's return.
#[test]
fn swapping_the_executable_under_a_running_launcher_stays_bounded_and_quiet() {
    use std::os::unix::fs::MetadataExt;
    let dir = std::env::temp_dir().join(format!("launch-gate-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let exe = dir.join("cmux");
    let identity = |path: &std::path::Path| {
        let m = std::fs::metadata(path).unwrap();
        Some(FileIdentity {
            dev: m.dev(),
            ino: m.ino(),
            size: m.size(),
            mtime_ns: m.mtime() * 1_000_000_000 + m.mtime_nsec(),
        })
    };
    // Each build is written aside and renamed over the executable (a new inode), as
    // installers and the dev tool do.
    let install = |contents: &[u8]| {
        let staged = dir.join("cmux.staged");
        std::fs::write(&staged, contents).unwrap();
        std::fs::rename(&staged, &exe).unwrap();
    };
    install(b"team-signed build");
    let trusted = std::fs::read(&exe).unwrap();

    let mut gate = Gate::default();
    let mut launches_by_second = std::collections::BTreeMap::<u64, u32>::new();
    let mut served_at = None;
    // The daemon is down for the whole run until a trusted launch.
    let mut daemon_up = false;
    const TICK: u64 = 20;
    const SWAP_AT: u64 = 1_000;
    const BACK_AT: u64 = 12 * 60_000;
    for now in (0..BACK_AT + 5_000).step_by(TICK as usize) {
        if now == SWAP_AT {
            install(b"ad-hoc build");
            daemon_up = false; // the swap stopped the daemon that ran
        }
        if now == BACK_AT {
            install(&trusted);
        }
        if daemon_up {
            continue;
        }
        let file = identity(&exe);
        match gate.admit(now, file) {
            Admit::Go => {
                *launches_by_second.entry(now / 1_000).or_default() += 1;
                let is_trusted = std::fs::read(&exe).unwrap() == trusted;
                if is_trusted && now >= BACK_AT {
                    gate.end(now, None, file);
                    daemon_up = true;
                    served_at = Some(now);
                } else if is_trusted {
                    // Before the swap: a daemon from before is being replaced; transient.
                    gate.end(now, Some(FailureClass::Transient), file);
                } else {
                    gate.end(now, Some(FailureClass::Untrusted), file);
                }
            }
            Admit::Join | Admit::Wait { .. } | Admit::Blocked => {}
        }
        // The notice is never the incident's banner: before the quiet bound
        // nothing, after it the reinstall words, never a Restart.
        let shown = notice(&gate, now, false);
        assert!(matches!(shown, Notice::None | Notice::Untrusted), "{now}: {shown:?}");
        // While a daemon answers (here: the launchd-started one after 3 min), nothing.
        if now > 3 * 60_000 {
            assert_eq!(notice(&gate, now, true), Notice::None);
        }
    }
    let busiest = launches_by_second.values().copied().max().unwrap_or(0);
    assert!(busiest <= 1, "launches in one second: {busiest} ({launches_by_second:?})");
    let total: u32 = launches_by_second.values().sum();
    assert!(total <= 4, "launches over 12 minutes: {total}");
    let served_at = served_at.expect("the daemon came back");
    assert!(served_at - BACK_AT <= TICK, "back {} ms after the trusted file", served_at - BACK_AT);
    std::fs::remove_dir_all(&dir).ok();
}

/// The JSON the app's `LaunchGate` sends and reads (`ops::call`), round trip.
#[test]
fn the_gate_ops_round_trip_as_the_app_calls_them() {
    use crate::ops::call;
    use serde_json::json;
    let identity = json!({ "dev": 1, "ino": 2, "size": 3, "mtimeNs": 4 });
    let admitted = call("launch_gate_admit", &json!({ "nowMs": 0, "identity": identity })).unwrap();
    assert_eq!(admitted["admit"], json!({ "decision": "go" }));
    let gate = call(
        "launch_gate_end",
        &json!({ "gate": admitted["gate"], "nowMs": 5, "failure": "untrusted", "identity": identity }),
    )
    .unwrap();
    assert_eq!(gate["failedInARow"], json!(1));
    let again =
        call("launch_gate_admit", &json!({ "gate": gate, "nowMs": 60_000, "identity": identity }))
            .unwrap();
    assert_eq!(again["admit"], json!({ "decision": "blocked" }));
    assert_eq!(
        call("launch_gate_notice", &json!({ "gate": gate, "nowMs": 60_000 })).unwrap(),
        json!("untrusted")
    );
    assert_eq!(
        call(
            "launch_gate_notice",
            &json!({ "gate": gate, "nowMs": 60_000, "socketAnswers": true })
        )
        .unwrap(),
        json!("none")
    );
    let served = call("launch_gate_end", &json!({ "gate": gate, "served": true })).unwrap();
    assert_eq!(served["failedInARow"], json!(0));
    let waiting = call(
        "launch_gate_end",
        &json!({ "gate": admitted["gate"], "nowMs": 5, "failure": "transient", "identity": identity }),
    )
    .unwrap();
    let wait =
        call("launch_gate_admit", &json!({ "gate": waiting, "nowMs": 505, "identity": identity }))
            .unwrap();
    assert_eq!(wait["admit"], json!({ "decision": "wait", "waitMs": 500 }));
    let class = call(
        "launch_gate_classify",
        &json!({ "error": { "kind": "launch_failed", "detail": "exit 1: {\"code\":\"server.different_state\"}", "description": "" } }),
    )
    .unwrap();
    assert_eq!(class, json!("transient"));
    assert_eq!(
        call("launch_gate_classify", &json!({ "acpmux": "untrustedExecutable" })).unwrap(),
        json!("untrusted")
    );
    assert_eq!(
        call("launch_gate_backoff_ms", &json!({ "failedInARow": 3 })).unwrap(),
        json!(4_000)
    );
}

#[test]
fn serving_socket_during_retry_keeps_launch_and_backoff() -> Result<(), crate::ops::OpError> {
    use crate::ops::call;
    use serde_json::json;

    let first = call("launch_gate_admit", &json!({ "nowMs": 0 }))?;
    assert_eq!(first["admit"], json!({ "decision": "go" }));
    let failed = call(
        "launch_gate_end",
        &json!({ "gate": first["gate"], "nowMs": 10, "failure": "transient" }),
    )?;
    let retry = call("launch_gate_admit", &json!({ "gate": failed, "nowMs": 1_010 }))?;
    assert_eq!(retry["admit"], json!({ "decision": "go" }));

    let observed = call("launch_gate_end", &json!({ "gate": retry["gate"], "served": true }))?;
    let concurrent = call("launch_gate_admit", &json!({ "gate": observed, "nowMs": 1_011 }))?;
    assert_eq!(concurrent["admit"], json!({ "decision": "join" }));
    assert_eq!(concurrent["gate"]["launches"], json!(2), "joining starts no additional launch");

    let failed_again = call(
        "launch_gate_end",
        &json!({ "gate": concurrent["gate"], "nowMs": 1_020, "failure": "transient" }),
    )?;
    let next = call("launch_gate_admit", &json!({ "gate": failed_again, "nowMs": 1_021 }))?;
    assert_eq!(next["admit"], json!({ "decision": "wait", "waitMs": 1_999 }));
    Ok(())
}
