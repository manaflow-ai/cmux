use super::*;

fn unlock(machine: &str, status: &str) -> CloudWakeHint {
    CloudWakeHint {
        v: cloud_wake_version(),
        machine: machine.into(),
        signal: "unlock".into(),
        enabled: true,
        allowed: true,
        loaded: true,
        status: Some(status.into()),
    }
}

/// The phone's whole flow over the Mac's rules: an unlock wakes a paused machine once, input
/// ends it `used`; a second wake with no input re-pauses after the bound, counted `false`.
#[test]
fn an_unlock_wakes_a_paused_machine_then_input_or_the_idle_bound_ends_it() {
    let mut hints = WakeHints::default();
    assert_eq!(
        answer(hints.hint(&to_hint(unlock("m", "paused")), 0)),
        CloudWakeAnswer { resume: true, reason: None }
    );
    // A second unlock while its resume is in flight starts nothing.
    assert_eq!(answer(hints.hint(&to_hint(unlock("m", "paused")), 10)).reason.as_deref(), Some("inFlight"));
    assert_eq!(hints.resumed("m", true, 100), Some(wake_hint::IDLE_BOUND_MS));
    let used = hints.input("m", 1_100).map(outcome);
    assert_eq!(used, Some(CloudWakeOutcome { tag: "used".into(), signal: "unlock".into(), ms: 1_000 }));
    assert_eq!(hints.input("m", 1_200), None, "input ends a hint wake once");

    let later = 10_000;
    assert!(answer(hints.hint(&to_hint(unlock("m", "paused")), later)).resume);
    hints.resumed("m", true, later);
    assert_eq!(
        idle(hints.idle("m", Some("starting"), later + 5)),
        CloudWakeIdle::Wait { check_after_ms: wake_hint::IDLE_BOUND_MS }
    );
    let due = later + wake_hint::IDLE_BOUND_MS;
    assert_eq!(
        idle(hints.idle("m", Some("running"), due)),
        CloudWakeIdle::Pause {
            outcome: CloudWakeOutcome {
                tag: "false".into(),
                signal: "unlock".into(),
                ms: wake_hint::IDLE_BOUND_MS
            }
        }
    );
    assert_eq!(idle(hints.idle("m", Some("running"), due + 1)), CloudWakeIdle::Done);
}

/// Off by default, awake machines untouched, unknown signals skipped: the same rules as the Mac.
#[test]
fn an_unlock_skips_when_off_awake_or_unknown() {
    let mut hints = WakeHints::default();
    let mut off = unlock("a", "paused");
    off.enabled = false;
    assert_eq!(answer(hints.hint(&to_hint(off), 0)).reason.as_deref(), Some("disabled"));
    assert_eq!(answer(hints.hint(&to_hint(unlock("b", "running")), 0)).reason.as_deref(), Some("notPaused"));
    let mut odd = unlock("c", "paused");
    odd.signal = "shake".into();
    assert_eq!(answer(hints.hint(&to_hint(odd), 0)).reason.as_deref(), Some("unknownSignal"));
    // A failed resume frees the machine and starts no idle check.
    assert!(answer(hints.hint(&to_hint(unlock("d", "paused")), 0)).resume);
    assert_eq!(hints.resumed("d", false, 5), None);
    assert_eq!(idle(hints.idle("d", Some("paused"), 50_000)), CloudWakeIdle::Done);
}

/// The process ledger behind the exported calls answers the same way.
#[test]
fn the_exported_calls_share_one_ledger() {
    let machine = "vm_cloud_wake_exported";
    assert!(cloud_wake_hint(unlock(machine, "paused")).resume);
    assert_eq!(cloud_wake_resumed(machine.into(), true), Some(wake_hint::IDLE_BOUND_MS));
    assert!(matches!(cloud_wake_idle(machine.into(), Some("running".into())), CloudWakeIdle::Wait { .. }));
    assert_eq!(cloud_wake_input(machine.into()).map(|ended| ended.tag), Some("used".into()));
    assert_eq!(cloud_wake_idle(machine.into(), Some("running".into())), CloudWakeIdle::Done);
}
