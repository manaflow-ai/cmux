//! The launch-times rules the app's LaunchTimesFileTests and LaunchStagesTests pinned, here where the rules
//! live: the row from the marks, the prior chat's columns, phases, stages, binders and the file's append.

use cmux_launch_times_core::{
    BINDER_COUNT, CAPACITY, FRONT_MARK, Launch, Marks, PHASE_MARKS, Record, STAGES, append,
    daemon_spawned, iso8601, lines, prior_chat_times, records, stage_spans,
};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::PathBuf;

fn marks(pairs: &[(&str, f64)]) -> Marks {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), *v)).collect()
}

fn base_marks() -> Marks {
    marks(&[
        ("main_start", 41.25),
        ("first_window_frame_committed", 512.04),
        ("home.first_page", 830.66),
        ("reveal.home", 830.7),
        ("dfl.menu", 200.0),
    ])
}

fn chat_marks() -> Marks {
    marks(&[
        (FRONT_MARK, 700.02),
        ("agent_pane.painted", 1234.47),
        ("agent_pane.transport_open", 1490.18),
    ])
}

fn merged(extra: &Marks) -> Marks {
    let mut out = base_marks();
    out.extend(extra.iter().map(|(k, v)| (k.clone(), *v)));
    out
}

fn launch(build: &str, marks: Marks, prewarmed: bool, reason: Option<&str>) -> Launch {
    Launch {
        marks,
        started_at: 1_800_000_000.0,
        version: "1.0.0".into(),
        build: build.into(),
        commit: Some("31583607".into()),
        prewarmed,
        prewarm_reason: reason.map(str::to_owned),
        workspaces: None,
        binders: HashMap::new(),
    }
}

fn record(build: &str, marks: Marks) -> Record {
    Record::from_launch(&launch(build, marks, false, None))
}

fn temp_file() -> (tempfile::TempDir, PathBuf) {
    let dir = tempfile::tempdir().expect("temp dir");
    let path = dir.path().join("sub").join("launch-times.jsonl");
    (dir, path)
}

fn line_of(record: Record) -> String {
    let (_dir, path) = temp_file();
    append(&path, record, false, CAPACITY).expect("append")
}

#[test]
fn a_record_carries_the_launches_times() {
    let r = Record::from_launch(&launch("200", base_marks(), true, None));
    assert_eq!(r.pre_main_ms, Some(41.3));
    assert_eq!(r.first_window_frame_ms, Some(512.0));
    assert_eq!(r.main_ms, Some(470.8), "main to the first frame");
    assert_eq!(r.home_first_page_ms, Some(830.7));
    assert_eq!(r.home_reveal_ms, Some(830.7));
    assert_eq!(r.home_revealed_by.as_deref(), Some("mark"));
    assert!(r.prewarmed);
    assert_eq!(
        (r.version.as_str(), r.build.as_str(), r.commit.as_deref()),
        ("1.0.0", "200", Some("31583607"))
    );
    assert_eq!(r.started_at, "2027-01-15T08:00:00Z");
    let mut deadline = base_marks();
    deadline.insert("reveal.home.by_deadline".into(), 1700.0);
    deadline.remove("home.first_page");
    deadline.insert("reveal.home".into(), 1700.0);
    let by_deadline = record("200", deadline);
    assert_eq!(by_deadline.home_revealed_by.as_deref(), Some("deadline"));
    assert_eq!(by_deadline.home_first_page_ms, None);
    assert_eq!(by_deadline.home_reveal_ms, Some(1700.0));
    assert_eq!(
        (r.window_usable_ms, r.first_shell_live_ms, r.no_snapshot),
        (None, None, Some(false))
    );
}

#[test]
fn a_bare_launch_records_when_its_window_took_keys_and_its_shell_went_live() {
    let r = record(
        "200",
        merged(&marks(&[
            ("launch.no_snapshot", 60.0),
            ("window_usable", 231.04),
            ("first_shell_live", 512.96),
        ])),
    );
    assert_eq!(r.no_snapshot, Some(true));
    assert_eq!(r.window_usable_ms, Some(231.0));
    assert_eq!(r.first_shell_live_ms, Some(513.0));
    let line = line_of(r);
    assert!(line.contains(r#""window_usable_ms":231,"#), "{line}");
    assert!(line.contains(r#""first_shell_live_ms":513,"#), "{line}");
    assert!(line.contains(r#""no_snapshot":true"#), "{line}");
}

#[test]
fn a_record_from_before_the_bare_launch_fields_reads_back() {
    let (_dir, path) = temp_file();
    std::fs::create_dir_all(path.parent().expect("folder")).expect("mkdir");
    let old = r#"{"build":"200","first_launch_of_build":true,"prewarmed":false,"started_at":"2027-01-15T08:00:00Z","version":"1.0.0"}"#;
    std::fs::write(&path, format!("{old}\nnot json\n")).expect("write");
    let rows = records(&path);
    assert_eq!(rows.len(), 1);
    assert_eq!((rows[0].no_snapshot, rows[0].window_usable_ms), (None, None));
}

#[test]
fn homes_time_is_its_saved_page_when_it_showed_first() {
    let mut m = base_marks();
    m.remove("home.first_page");
    m.insert("home.saved_page_shown".into(), 640.04);
    m.insert("reveal.home".into(), 640.1);
    let r = record("200", m);
    assert_eq!(r.home_first_page_ms, Some(640.0));
    assert_eq!(r.home_revealed_by.as_deref(), Some("mark"));
}

#[test]
fn a_launch_writes_one_line_that_reads_back() {
    let (_dir, path) = temp_file();
    let made = Record::from_launch(&launch("200", base_marks(), true, Some("main")));
    let line = append(&path, made.clone(), false, CAPACITY).expect("append");
    assert_eq!(
        std::fs::read_to_string(&path).expect("read"),
        format!("{line}\n"),
        "one line per launch"
    );
    let json: serde_json::Map<String, serde_json::Value> =
        serde_json::from_str(&line).expect("json");
    let keys: Vec<&str> = json.keys().map(String::as_str).collect();
    let mut expected_keys = vec![
        "started_at",
        "version",
        "build",
        "commit",
        "pre_main_ms",
        "main_ms",
        "first_window_frame_ms",
        "home_first_page_ms",
        "reveal_home_ms",
        "home_revealed_by",
        "no_snapshot",
        "prewarmed",
        "prewarm_reason",
        "first_launch_of_build",
        "phases",
        "stages",
        "launch_kind",
    ];
    expected_keys.sort_unstable();
    assert_eq!(keys, expected_keys, "the keys, sorted");
    let mut expected = made;
    expected.first_launch_of_build = true;
    expected.launch_kind = Some("warm".into()); // a prewarmed launch is warm
    assert_eq!(records(&path), vec![expected]);
}

#[test]
fn only_another_builds_launch_before_makes_the_first_launch_of_a_build() {
    let (_dir, path) = temp_file();
    for build in ["199", "200", "200"] {
        append(&path, record(build, base_marks()), false, CAPACITY).expect("append");
    }
    let rows = records(&path);
    assert_eq!(
        rows.iter().map(|r| r.first_launch_of_build).collect::<Vec<_>>(),
        [true, true, false]
    );
    assert_eq!(
        rows.iter().map(|r| r.launch_kind.clone().unwrap_or_default()).collect::<Vec<_>>(),
        ["cold", "cold", "warm"]
    );
}

#[test]
fn the_file_keeps_only_the_last_launches() {
    let (_dir, path) = temp_file();
    for build in 1..=(CAPACITY + 12) {
        append(&path, record(&build.to_string(), base_marks()), false, CAPACITY).expect("append");
    }
    assert_eq!(lines(&path).len(), CAPACITY);
    let builds: Vec<String> = records(&path).into_iter().map(|r| r.build).collect();
    let want: Vec<String> = (13..=(CAPACITY + 12)).map(|b| b.to_string()).collect();
    assert_eq!(builds, want, "the newest, oldest first");
}

#[test]
fn an_oversized_file_is_started_over() {
    let (_dir, path) = temp_file();
    std::fs::create_dir_all(path.parent().expect("folder")).expect("mkdir");
    std::fs::write(&path, vec![b'x'; 300 * 1024]).expect("write");
    append(&path, record("200", base_marks()), false, CAPACITY).expect("append");
    assert_eq!(records(&path).len(), 1);
}

#[test]
fn a_chat_in_front_fills_the_prior_chats_columns() {
    let r = record("200", merged(&chat_marks()));
    assert_eq!(r.prior_chat_painted_ms, Some(1234.5), "in front and drawn");
    assert_eq!(r.prior_chat_live_ms, Some(1490.2), "and its stream open");
    let mut early = chat_marks();
    early.insert("agent_pane.transport_open".into(), 900.0);
    assert_eq!(
        record("200", merged(&early)).prior_chat_live_ms,
        Some(1234.5),
        "live is never before drawn"
    );
    let line = line_of(r);
    assert!(
        line.contains(r#""prior_chat_painted_ms":1234.5"#)
            && line.contains(r#""prior_chat_live_ms":1490.2"#)
    );
}

#[test]
fn no_chat_in_front_leaves_the_prior_chats_columns_out() {
    let mut not_front = chat_marks();
    not_front.remove(FRONT_MARK);
    let mut not_live = chat_marks();
    not_live.remove("agent_pane.transport_open");
    for m in [base_marks(), merged(&not_front), merged(&not_live)] {
        assert_eq!(prior_chat_times(&m), None);
        let r = record("200", m);
        assert_eq!((r.prior_chat_painted_ms, r.prior_chat_live_ms), (None, None));
        assert!(!line_of(r).contains("prior_chat"));
    }
}

#[test]
fn the_rewrite_replaces_the_launchs_row_and_keeps_its_chat_and_workspaces() {
    let (_dir, path) = temp_file();
    append(&path, record("199", base_marks()), false, CAPACITY).expect("append");
    let mut first = launch("200", base_marks(), true, Some("full"));
    first.workspaces = Some(3);
    append(&path, Record::from_launch(&first), true, CAPACITY).expect("first");
    let chat = Launch { marks: merged(&chat_marks()), workspaces: None, ..first.clone() };
    append(&path, Record::from_launch(&chat), true, CAPACITY).expect("rewrite");
    // A late first write (Home's gate after the chat) keeps the chat's columns and is no third line.
    append(&path, Record::from_launch(&first), true, CAPACITY).expect("late");
    let rows = records(&path);
    assert_eq!(rows.iter().map(|r| r.build.as_str()).collect::<Vec<_>>(), ["199", "200"]);
    let last = &rows[1];
    assert_eq!((last.prior_chat_painted_ms, last.prior_chat_live_ms), (Some(1234.5), Some(1490.2)));
    assert_eq!(last.workspaces, Some(3));
    assert!(last.first_launch_of_build, "the launch before the rewritten row is 199's");
    assert_eq!(last.launch_kind.as_deref(), Some("warm"));
    // Another launch (another start) is appended even when rewriting.
    let later = Launch { started_at: 1_800_000_100.0, ..first };
    append(&path, Record::from_launch(&later), true, CAPACITY).expect("next launch");
    assert_eq!(records(&path).len(), 3);
}

#[test]
fn a_row_carries_the_launches_phases() {
    let phases: Marks = PHASE_MARKS
        .iter()
        .enumerate()
        .map(|(i, name)| ((*name).to_owned(), 30.0 + i as f64 * 3.04))
        .collect();
    let r = record("200", merged(&phases));
    let got = r.phases.clone().expect("phases");
    let want: BTreeMap<String, f64> =
        phases.iter().map(|(k, v)| (k.clone(), (v * 10.0).round() / 10.0)).collect();
    let mut want_with_reveal = want;
    want_with_reveal.insert("reveal.home".into(), 830.7);
    assert_eq!(got, want_with_reveal);
    let line = line_of(r);
    assert!(line.contains(r#""phases":{"#), "{line}");
    assert!(!line.contains(r#""home.first_page""#), "only phase marks go under phases");
    let bare = record("200", marks(&[("main_start", 41.0)]));
    assert_eq!(bare.phases, None);
    assert!(!line_of(bare).contains("phases"));
    let unique: HashSet<&str> = PHASE_MARKS.iter().copied().collect();
    assert_eq!(unique.len(), PHASE_MARKS.len(), "no phase mark twice");
}

#[test]
fn a_row_keeps_the_slowest_binders() {
    let mut l = launch("200", marks(&[("main_start", 41.0)]), false, None);
    l.commit = None;
    l.binders = (0..40).map(|i| (format!("Binder{i}.bind"), f64::from(i) / 3.0)).collect();
    let r = Record::from_launch(&l);
    let binders = r.binders.clone().expect("binders");
    assert_eq!(binders.len(), BINDER_COUNT);
    assert_eq!(binders.get("Binder39.bind"), Some(&13.0));
    assert_eq!(binders.get("Binder24.bind"), Some(&8.0));
    assert_eq!(binders.get("Binder25.bind"), Some(&8.33));
    assert_eq!(binders.get("Binder23.bind"), None);
    assert!(line_of(r).contains(r#""binders":{"#));
    assert_eq!(record("200", marks(&[("main_start", 41.0)])).binders, None);
}

#[test]
fn a_row_without_phases_still_decodes() {
    let line = r#"{"build":"200","commit":"31583607","first_launch_of_build":true,"first_window_frame_ms":512,"main_ms":470.8,"pre_main_ms":41.3,"prewarmed":false,"started_at":"2027-01-15T08:00:00Z","version":"1.0.0"}"#;
    let r = Record::parse(line).expect("row");
    assert_eq!((r.phases, r.main_ms), (None, Some(470.8)));
    assert_eq!(r.line(), line, "the same bytes back");
}

#[test]
fn stages_are_the_earliest_of_their_marks() {
    let m = marks(&[
        ("main_start", 41.0),
        ("dfl.windows", 300.0),
        ("first_window_flushed", 280.0),
        ("window_usable", 700.0),
        ("terminal_echo", 650.0),
        ("cef.ready", -1.0),
    ]);
    let spans = stage_spans(&m);
    assert_eq!(spans.get("premain"), Some(&41.0));
    assert_eq!(spans.get("first_window_shown"), Some(&280.0));
    assert_eq!(spans.get("first_interaction"), Some(&650.0));
    assert_eq!(spans.get("webview_ready"), None, "a negative mark is no stage");
    assert_eq!(STAGES.len(), 14);
    assert_eq!(STAGES.first().map(|s| s.0), Some("dyld"));
    assert_eq!(STAGES.last().map(|s| s.0), Some("first_interaction"));
}

#[test]
fn the_daemon_is_spawned_or_reused_by_its_earlier_mark() {
    assert_eq!(daemon_spawned(&marks(&[("daemon.spawned", 290.0)])), Some(true));
    assert_eq!(daemon_spawned(&marks(&[("daemon.reused", 290.0)])), Some(false));
    assert_eq!(
        daemon_spawned(&marks(&[("daemon.spawned", 299.0), ("daemon.reused", 290.0)])),
        Some(false)
    );
    assert_eq!(daemon_spawned(&marks(&[])), None);
}

#[test]
fn started_at_is_iso8601_utc_whole_seconds() {
    assert_eq!(iso8601(0.0), "1970-01-01T00:00:00Z");
    assert_eq!(iso8601(1_800_000_000.9), "2027-01-15T08:00:00Z");
    assert_eq!(iso8601(951_782_400.0), "2000-02-29T00:00:00Z");
}
