use super::*;

fn m(state: RunState, since: u64, labels: &[(&str, &str)]) -> MachineMeta {
    MachineMeta {
        id: "m-1".into(),
        name: "cmux-x".into(),
        image: "default".into(),
        vcpus: 1,
        mem_mib: 256,
        labels: labels.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
        egress: Egress::default(),
        slot: 1,
        pid: 0,
        state,
        from_snapshot: None,
        created_unix_ms: 1,
        on_disk: state == RunState::Paused,
        state_since_ms: since,
        shared_base: false,
        dirty_base: false,
        own_mem: false,
        lost: None,
    }
}

const G: Option<Duration> = Some(Duration::from_secs(600));

#[test]
fn off_by_default_does_nothing() {
    let r = m(RunState::Running, 1, &[]);
    assert_eq!(due(&r, u64::MAX / 2, 1, None), None);
    let p = m(RunState::Paused, 1, &[]);
    assert_eq!(due(&p, u64::MAX / 2, 1, None), None);
}

#[test]
fn unrenewed_running_pauses_after_grace_only() {
    let r = m(RunState::Running, 1_000, &[]);
    assert_eq!(due(&r, 1_000 + 599_999, 1_000, G), None);
    assert_eq!(due(&r, 1_000 + 600_000, 1_000, G), Some(LeaseAction::PauseUnrenewed));
    // Renewed recently: kept running.
    assert_eq!(due(&r, 10_000_000, 9_999_000, G), None);
}

#[test]
fn unrenewed_paused_is_kept_never_deleted() {
    let p = m(RunState::Paused, 1_000, &[]);
    assert_eq!(due(&p, 1_000_000_000, 0, G), None);
}

#[test]
fn max_run_pauses() {
    let r = m(RunState::Running, 1_000, &[(MAX_RUN_LABEL, "60")]);
    assert_eq!(due(&r, 60_999, 60_999, None), None);
    assert_eq!(due(&r, 61_000, 61_000, None), Some(LeaseAction::PauseMaxRun));
    // No clock (a meta.json from before state_since_ms): never judged.
    let old = m(RunState::Running, 0, &[(MAX_RUN_LABEL, "60")]);
    assert_eq!(due(&old, 1_000_000_000, 1_000_000_000, None), None);
}

#[test]
fn delete_after_deletes_only_paused() {
    let p = m(RunState::Paused, 1_000, &[(DELETE_AFTER_LABEL, "3600")]);
    assert_eq!(due(&p, 3_600_999, 0, G), None);
    assert_eq!(due(&p, 3_601_000, 0, G), Some(LeaseAction::DeleteAfter));
    let r = m(RunState::Running, 1_000, &[(DELETE_AFTER_LABEL, "1")]);
    assert_eq!(due(&r, 1_000_000, 1_000_000, None), None);
    let bad = m(RunState::Paused, 1_000, &[(DELETE_AFTER_LABEL, "0")]);
    assert_eq!(due(&bad, u64::MAX / 2, 0, None), None);
}
