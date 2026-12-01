use super::*;
use serde_json::json;

fn names() -> Names {
    Names { device: "Leo's MacBook Pro".into(), machine: "Cloud".into() }
}

fn line(status: serde_json::Value) -> Line {
    read(&json!({"chat": "c1", "status": status, "unknown": []}).to_string()).unwrap()
}

fn status(state: &str, set: (u64, u64), full: serde_json::Value) -> serde_json::Value {
    json!({
        "schema": "cmux.sync-status.v1", "state": state,
        "working_set": {"files": set.1, "bytes": set.1 * 100, "held_files": set.0, "held_bytes": set.0 * 100},
        "full": full,
    })
}

#[test]
fn nothing_read_yet_is_unknown_and_shows_no_bridge() {
    let view = view(None, &names());
    assert_eq!(view.phase, Phase::Unknown);
    assert!(!view.active);
    assert_eq!(view.waiting_for, None);
    assert_eq!(view.steps.len(), 3);
}

#[test]
fn other_lines_are_not_the_followers() {
    assert_eq!(read("cmux link project: something"), None);
    assert_eq!(read(r#"{"progress":{"phase":"copy"}}"#), None);
}

#[test]
fn the_working_set_runs_first_with_its_own_numbers() {
    let line = line(status(
        "syncing",
        (3, 12),
        json!({"files": 900, "bytes": 90_000, "held_files": 3, "held_bytes": 300, "rate_bytes_per_s": 50, "eta_s": 40}),
    ));
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::WorkingSet);
    assert!(view.active);
    assert!(!view.safe_to_disconnect);
    assert_eq!((view.files_done, view.files_total), (3, 12));
    assert_eq!(view.percent, 25);
    let progress: Vec<Progress> = view.steps.iter().map(|step| step.progress).collect();
    assert_eq!(progress, [Progress::Done, Progress::Running, Progress::Pending]);
}

#[test]
fn the_rest_runs_once_the_chats_files_are_held() {
    let line = line(status(
        "ready",
        (12, 12),
        json!({"files": 900, "bytes": 90_000, "held_files": 450, "held_bytes": 45_000, "rate_bytes_per_s": 1000, "eta_s": 45}),
    ));
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::Rest);
    assert!(view.safe_to_disconnect);
    assert_eq!((view.files_done, view.files_total), (450, 900));
    assert_eq!((view.bytes_done, view.bytes_total), (45_000, 90_000));
    assert_eq!((view.percent, view.rate_bytes_per_s, view.eta_s), (50, 1000, Some(45)));
    assert_eq!(view.steps[2].progress, Progress::Running);
}

#[test]
fn a_mac_that_is_away_is_waited_for_by_name() {
    let line = line(status(
        "syncing",
        (3, 12),
        json!({"files": 900, "bytes": 90_000, "held_files": 30, "held_bytes": 3000, "rate_bytes_per_s": 77, "eta_s": 9, "paused": "away"}),
    ));
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::Waiting);
    assert_eq!(view.waiting_for.as_deref(), Some("Leo's MacBook Pro"));
    assert_eq!(
        (view.rate_bytes_per_s, view.eta_s),
        (0, None),
        "a paused copy shows no rate or ETA"
    );
    assert_eq!(view.steps[1].progress, Progress::Waiting);
    assert_eq!(view.steps[2].progress, Progress::Pending);
}

#[test]
fn a_machine_this_device_cannot_reach_is_waited_for_instead() {
    let unreachable =
        read(r#"{"chat":"c1","status":null,"unknown":[],"unreachable":true}"#).unwrap();
    let view = view(Some(&unreachable), &names());
    assert_eq!(view.phase, Phase::Waiting);
    assert!(view.active);
    assert_eq!(view.waiting_for.as_deref(), Some("Cloud"));
}

#[test]
fn a_stopped_copy_is_not_waiting_for_anyone() {
    let line = line(status(
        "ready",
        (12, 12),
        json!({"files": 900, "bytes": 90_000, "held_files": 30, "held_bytes": 3000, "paused": "stopped"}),
    ));
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::Rest);
    assert_eq!(view.waiting_for, None);
}

#[test]
fn done_is_one_hundred_percent_and_the_bridge_goes() {
    let line = line(status(
        "ready",
        (12, 12),
        json!({"files": 900, "bytes": 90_000, "held_files": 900, "held_bytes": 90_000, "done": true, "paused": "away"}),
    ));
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::Done);
    assert!(!view.active);
    assert_eq!(view.percent, 100);
    assert_eq!(view.waiting_for, None, "a finished sync waits for nobody");
    assert!(view.steps.iter().all(|step| step.progress == Progress::Done));
}

#[test]
fn almost_done_never_reads_one_hundred() {
    let line = line(status(
        "ready",
        (1, 1),
        json!({"files": 2, "bytes": 1_000_000, "held_files": 1, "held_bytes": 999_999}),
    ));
    assert_eq!(view(Some(&line), &names()).percent, 99);
}

#[test]
fn a_folder_past_the_copys_budget_says_online_only_not_a_bar_that_never_ends() {
    let line = line(status(
        "ready",
        (12, 12),
        json!({"files": 900, "bytes": 90_000, "held_files": 100, "held_bytes": 10_000, "online_only_past_bytes": 10_000, "eta_s": 5}),
    ));
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::OnlineOnly);
    assert_eq!(view.eta_s, None);
    assert_eq!(view.steps[2].progress, Progress::OnlineOnly);
}

#[test]
fn a_machine_that_cannot_say_shows_no_bridge() {
    let line = read(r#"{"chat":"c1","status":null,"unknown":[{"name":"chat-c1"}]}"#).unwrap();
    let view = view(Some(&line), &names());
    assert_eq!(view.phase, Phase::Unknown);
    assert!(!view.active);
}
