use super::*;

fn counts(files: u64, bytes: u64, held_files: u64, held_bytes: u64) -> Counts {
    Counts { files, bytes, held_files, held_bytes }
}

fn running(rate: u64, remaining: u64) -> CopyState {
    CopyState {
        running: true,
        rate_bytes_per_s: rate,
        remaining_bytes: remaining,
        ..CopyState::default()
    }
}

#[test]
fn ready_only_once_every_working_set_byte_is_held() {
    let full = counts(10, 1000, 3, 300);
    let copy = running(100, 700);
    let partial = TreeStatus::of(counts(3, 300, 2, 200), full, 0, &copy);
    assert_eq!(partial.state, State::Syncing);
    let held = TreeStatus::of(counts(3, 300, 3, 300), full, 0, &copy);
    assert_eq!(held.state, State::Ready);
    assert!(!held.full.done);
}

#[test]
fn an_empty_working_set_is_ready_only_when_the_tree_is_done() {
    let copy = running(100, 0);
    let empty = Counts::default();
    assert_eq!(TreeStatus::of(empty, counts(2, 20, 1, 10), 0, &copy).state, State::Syncing);
    let done = TreeStatus::of(empty, counts(2, 20, 2, 20), 0, &copy);
    assert_eq!(done.state, State::Ready);
    assert!(done.full.done);
    assert_eq!(done.full.eta_s, Some(0));
    assert_eq!(done.full.rate_bytes_per_s, 0);
    assert_eq!(done.full.paused, None);
}

#[test]
fn eta_is_what_the_copy_has_left_at_its_rate() {
    let tree = TreeStatus::of(counts(1, 1, 1, 1), counts(10, 1000, 4, 400), 0, &running(100, 650));
    assert_eq!(tree.full.eta_s, Some(7)); // 650 bytes left (rebuildable ones too) at 100 B/s
    assert_eq!(tree.full.rate_bytes_per_s, 100);
    assert!((tree.full.percent_bytes - 40.0).abs() < f64::EPSILON);
    assert!((tree.full.percent_files - 40.0).abs() < f64::EPSILON);
    // The copy's own remainder is never less than what the totals lack.
    let tree = TreeStatus::of(counts(1, 1, 1, 1), counts(10, 1000, 4, 400), 0, &running(100, 0));
    assert_eq!(tree.full.eta_s, Some(6));
}

#[test]
fn a_tree_past_the_budget_says_online_only_and_no_eta() {
    let copy = CopyState {
        running: false,
        rate_bytes_per_s: 100,
        online_only_past_bytes: Some(384 << 20),
        ..CopyState::default()
    };
    let tree = TreeStatus::of(counts(1, 1, 1, 1), counts(10, 1 << 30, 5, 400 << 20), 0, &copy);
    assert_eq!(tree.full.online_only_past_bytes, Some(384 << 20));
    assert_eq!(tree.full.eta_s, None);
    assert_eq!(tree.full.paused, None);
    assert!(!tree.full.done);
    assert_eq!(tree.state, State::Ready);
}

#[test]
fn a_stopped_copy_is_paused_away_or_stopped() {
    let full = counts(2, 20, 1, 10);
    let away = CopyState { away: true, ..CopyState::default() };
    assert_eq!(Full::of(full, &away).paused, Some(Paused::Away));
    assert_eq!(Full::of(full, &CopyState::default()).paused, Some(Paused::Stopped));
    assert_eq!(Full::of(full, &running(0, 10)).paused, None);
    assert_eq!(Full::of(full, &running(0, 10)).eta_s, None);
}

#[test]
fn rebuildable_names() {
    for name in ["target", "node_modules", ".build", ".next", "DerivedData"] {
        assert!(is_rebuildable(name), "{name}");
    }
    assert!(!is_rebuildable("src"));
    assert!(!is_rebuildable("targets"));
}

#[test]
fn a_chat_is_ready_when_every_tree_is_and_sums_them() {
    let ready = TreeStatus::of(counts(1, 10, 1, 10), counts(4, 40, 2, 20), 5, &running(10, 20));
    let syncing = TreeStatus::of(counts(2, 20, 1, 10), counts(6, 60, 1, 10), 7, &running(30, 50));
    let chat = SyncStatus::of(vec![ready.clone(), ready.clone()]);
    assert_eq!(chat.state, State::Ready);
    let chat = SyncStatus::of(vec![ready, syncing]);
    assert_eq!(chat.schema, SCHEMA);
    assert_eq!(chat.state, State::Syncing);
    assert_eq!(chat.working_set, counts(3, 30, 2, 20));
    assert_eq!((chat.full.files, chat.full.bytes, chat.full.held_bytes), (10, 100, 30));
    assert_eq!(chat.full.rate_bytes_per_s, 40);
    assert_eq!(chat.full.eta_s, Some(2)); // the slower tree: 50 bytes at 30 B/s
    assert_eq!(chat.rebuildable_bytes, 12);
    assert_eq!(chat.trees.len(), 2);
    assert_eq!(SyncStatus::of(Vec::new()).state, State::Syncing);
}

#[test]
fn a_chat_with_a_tree_away_is_paused_away() {
    let away = TreeStatus::of(
        counts(1, 1, 0, 0),
        counts(2, 2, 0, 0),
        0,
        &CopyState { away: true, ..CopyState::default() },
    );
    let stopped = TreeStatus::of(counts(1, 1, 0, 0), counts(2, 2, 0, 0), 0, &CopyState::default());
    let chat = SyncStatus::of(vec![stopped, away]);
    assert_eq!(chat.full.paused, Some(Paused::Away));
    assert_eq!(chat.full.eta_s, None);
}

#[test]
fn the_json_is_the_contract() {
    let tree = TreeStatus {
        name: "p".into(),
        at: "/w/p".into(),
        ..TreeStatus::of(counts(1, 2, 1, 2), counts(3, 4, 1, 2), 9, &CopyState::default())
    };
    let value = serde_json::to_value(SyncStatus::of(vec![tree])).unwrap();
    assert_eq!(value["schema"], "cmux.sync-status.v1");
    assert_eq!(value["state"], "ready");
    assert_eq!(value["working_set"]["held_bytes"], 2);
    assert_eq!(value["full"]["paused"], "stopped");
    assert_eq!(value["full"]["online_only_past_bytes"], serde_json::Value::Null);
    assert_eq!(value["full"]["done"], false);
    assert_eq!(value["rebuildable_bytes"], 9);
    assert_eq!(value["trees"][0]["name"], "p");
    assert_eq!(value["trees"][0]["at"], "/w/p");
    let back: SyncStatus = serde_json::from_value(value).unwrap();
    assert_eq!(back.trees.len(), 1);
}

#[test]
fn the_rate_follows_the_copy() {
    let mut rate = Rate::default();
    rate.sample(1000, Duration::from_secs(1));
    assert_eq!(rate.bytes_per_s(), 1000);
    for _ in 0..100 {
        rate.sample(200, Duration::from_secs(1));
    }
    assert!((195..=205).contains(&rate.bytes_per_s()), "{}", rate.bytes_per_s());
    let progress = Progress::default();
    let start = Instant::now();
    progress.start(500, start);
    progress.moved(50, start + Duration::from_millis(10)); // too short to sample alone
    progress.moved(50, start + Duration::from_millis(200));
    let state = progress.state(100, false);
    assert!(state.running);
    assert_eq!(state.rate_bytes_per_s, 500);
    assert_eq!(progress.moved_bytes(), 100);
    progress.end(CopyEnd { full: true, ..CopyEnd::default() });
    let state = progress.state(100, false);
    assert!(!state.running);
    assert_eq!(state.online_only_past_bytes, Some(500));
    progress.end(CopyEnd { away: true, ..CopyEnd::default() });
    assert!(progress.state(0, false).away);
    assert_eq!(progress.state(0, true).online_only_past_bytes, Some(500));
}

#[test]
fn a_copy_stopped_by_an_away_mac_is_resumed_once() {
    let progress = Progress::default();
    assert!(!progress.resume_after_away(), "a copy that never ran");
    progress.start(100, Instant::now());
    assert!(!progress.resume_after_away(), "a copy that runs");
    progress.end(CopyEnd { away: true, ..CopyEnd::default() });
    assert!(progress.resume_after_away(), "the Mac is back: the copy goes on");
    assert!(!progress.resume_after_away(), "a second dial starts no second copy");
    assert!(progress.state(10, false).running, "claimed: the status says it runs");
    progress.end(CopyEnd { complete: true, ..CopyEnd::default() });
    assert!(!progress.resume_after_away(), "a finished copy");
    progress.end(CopyEnd { full: true, ..CopyEnd::default() });
    assert!(!progress.resume_after_away(), "a copy the disk stopped");
}
