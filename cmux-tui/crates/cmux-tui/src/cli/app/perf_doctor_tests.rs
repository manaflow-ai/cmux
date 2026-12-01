use super::*;
use crate::cli::app::AppCommand;

fn args(text: &str) -> Vec<String> {
    text.split_whitespace().map(String::from).collect()
}

#[test]
fn parse_defaults_writes_no_log() {
    let AppCommand::PerfDoctor(command) = parse(&args("perf doctor")).unwrap() else { panic!() };
    assert_eq!(
        command,
        Command { seconds: DEFAULT_SECONDS, top: DEFAULT_TOP, log: None, record: false }
    );
}

#[test]
fn parse_takes_seconds_top_and_log_file() {
    let AppCommand::PerfDoctor(command) =
        parse(&args("perf doctor --seconds 30 --top 5 --log-file /tmp/x.jsonl")).unwrap()
    else {
        panic!()
    };
    assert_eq!(command.seconds, 30);
    assert_eq!(command.top, 5);
    assert_eq!(command.log, Some(PathBuf::from("/tmp/x.jsonl")));
}

#[test]
fn parse_refuses_out_of_range_and_other_verbs() {
    for bad in [
        "perf",
        "perf run",
        "perf doctor --seconds 0",
        "perf doctor --seconds 121",
        "perf doctor --top 0",
        "perf doctor --top 51",
        "perf doctor --wat",
        "perf doctor --record",
        "perf doctor --record 0s",
        "perf doctor --record 121s",
        "perf doctor --record 60m",
        "perf doctor --record 60s --seconds 60",
    ] {
        assert!(parse(&args(bad)).is_err(), "{bad}");
    }
}

#[test]
fn pids_are_each_read_once_app_first() {
    let handover = json!({
        "app_pid": 10, "daemon_pids": [20, 10],
        "chats": [{"tab": "a", "pid": 30}, {"tab": "b", "pid": 30}, {"tab": "c", "pid": null}],
    });
    assert_eq!(pids(&handover), vec![10, 20, 30]);
}

#[test]
fn layout_counts_per_frame_and_ranks_callers_by_window_delta() {
    let before = json!({
        "layout_root_layouts": 100, "pane_snapshots": 5,
        "sources": {"layout A.swift:1": 90, "snapshot B.swift:2": 5},
        "pane_count_changes": [1, 2],
    });
    let after = json!({
        "layout_root_layouts": 160, "pane_snapshots": 25,
        "sources": {"layout A.swift:1": 100, "snapshot B.swift:2": 25, "layout C.swift:3": 30},
        "pane_count_changes": [1, 2, 1, 2, 1],
    });
    let report = layout(&before, &after, 60, 2);
    assert_eq!(report["counters"]["layout_root_layouts"], json!({"count": 60, "per_frame": 1.0}));
    assert_eq!(report["counters"]["pane_snapshots"]["count"], 20);
    // C (30 in the window) outranks A, which was hot before but only ran 10 times now.
    let top = report["top_callers"].as_array().unwrap();
    assert_eq!(top.len(), 2);
    assert_eq!(top[0], json!({"kind": "layout", "site": "C.swift:3", "count": 30, "share": 0.5}));
    assert_eq!(top[1]["site"], "B.swift:2");
    assert_eq!(report["callers_total"], 60);
    assert_eq!(report["pane_count_changes"], json!([1, 2, 1]));
    assert_eq!(report["pane_count_flips"], 1);
}

#[test]
fn layout_without_sources_says_so_instead_of_an_empty_list() {
    let report = layout(&json!({"pane_snapshots": 1}), &json!({"pane_snapshots": 3}), 0, 5);
    assert_eq!(report["top_callers"], Value::Null);
    assert_eq!(report["counters"]["pane_snapshots"], json!({"count": 2, "per_frame": null}));
}

#[test]
fn new_pane_counts_survive_the_ring_rolling_over() {
    let before = json!([1, 2, 3, 4]);
    let after = json!([3, 4, 5, 6]);
    assert_eq!(new_pane_counts(&before, &after), vec![5, 6]);
    assert_eq!(new_pane_counts(&json!([]), &json!([1])), vec![1]);
}

#[test]
fn processes_give_cpu_over_the_window_and_share_a_page_process() {
    let mut measured = Measured {
        wall_ns: 2_000_000_000,
        handover: Ok(json!({
            "app_pid": 1, "daemon_pids": [2],
            "chats": [{"tab": "t1", "pid": 3}, {"tab": "t2", "pid": 3}, {"tab": "t3", "pid": null}],
        })),
        ..Measured::default()
    };
    for (pid, cpu0, cpu1, mem) in
        [(1, 0, 1_000_000_000, 500), (2, 0, 100_000_000, 100), (3, 0, 0, 50)]
    {
        let at = |cpu_ns, memory_bytes| Sample {
            cpu_ns,
            memory_bytes,
            wakeups: None,
            disk_written_bytes: None,
        };
        measured.before.insert(pid, at(cpu0, mem));
        measured.after.insert(pid, at(cpu1, mem + 10));
    }
    let report = processes(&measured);
    let rows = report["rows"].as_array().unwrap();
    assert_eq!(rows[0]["role"], "app");
    assert_eq!(rows[0]["cpu_pct"], 50.0);
    assert_eq!(rows[1]["cpu_pct"], 5.0);
    assert_eq!(rows[2]["chats"], json!(["t1", "t2"]));
    assert_eq!(rows[2]["memory_change_bytes"], 10);
    assert_eq!(report["cpu_pct_total"], 55.0);
    assert_eq!(report["memory_bytes_total"], 680);
    assert_eq!(report["chats_without_process"], json!(["t3"]));
}

#[test]
fn child_processes_report_wakeups_and_disk_writes_per_second() {
    // The perf helper on Leo's laptop (2026-11-30): the app at 190% CPU and acpmux at 150%. Each process under
    // the app or a daemon is a row, with its wakeups (timers, polling, watchers) and disk writes (store writes,
    // logs) per second.
    let mut measured = Measured {
        wall_ns: 2_000_000_000,
        handover: Ok(json!({"app_pid": 1, "daemon_pids": [2]})),
        related: vec![(7, "child"), (8, "child")],
        ..Measured::default()
    };
    for (pid, name, cpu1, wake1, disk1) in [
        (1, "cmux NEXT", 3_800_000_000, 20_000, 4_000_000),
        (2, "acpmux", 3_000_000_000, 9_000, 2_000_000),
        (7, "cmux-tui-host", 100_000_000, 400, 0),
        (8, "claude", 0, 0, 0),
    ] {
        measured.names.insert(pid, name.into());
        let at = |cpu_ns, wakeups, disk| Sample {
            cpu_ns,
            memory_bytes: 1,
            wakeups: Some(wakeups),
            disk_written_bytes: Some(disk),
        };
        measured.before.insert(pid, at(0, 0, 0));
        measured.after.insert(pid, at(cpu1, wake1, disk1));
    }
    let report = processes(&measured);
    let rows = report["rows"].as_array().unwrap();
    let names: Vec<&str> = rows.iter().map(|row| row["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["cmux NEXT", "acpmux", "cmux-tui-host", "claude"]);
    assert_eq!(rows[0]["cpu_pct"], 190.0);
    assert_eq!(rows[0]["wakeups_per_s"], 10_000.0);
    assert_eq!(rows[0]["disk_write_bytes_per_s"], 2_000_000.0);
    assert_eq!(rows[1]["role"], "daemon");
    assert_eq!(rows[1]["cpu_pct"], 150.0);
    assert_eq!(rows[2]["role"], "child");
    assert_eq!(rows[2]["wakeups_per_s"], 200.0);
    let text = human(&json!({"processes": report}));
    assert!(
        text.contains("wakeups/s") && text.contains("written/s") && text.contains("cmux-tui-host"),
        "{text}"
    );
}

#[test]
fn a_platform_without_activity_counts_reports_null_rates() {
    let mut measured =
        Measured { wall_ns: 1, handover: Ok(json!({"app_pid": 1})), ..Measured::default() };
    let at = Sample { cpu_ns: 0, memory_bytes: 1, wakeups: None, disk_written_bytes: None };
    measured.before.insert(1, at);
    measured.after.insert(1, at);
    let row = &processes(&measured)["rows"][0];
    assert!(row["wakeups_per_s"].is_null() && row["disk_write_bytes_per_s"].is_null());
}

#[test]
fn a_process_that_ended_meanwhile_is_gone_not_zero() {
    let mut measured =
        Measured { wall_ns: 1, handover: Ok(json!({"app_pid": 1})), ..Measured::default() };
    measured
        .before
        .insert(1, Sample { cpu_ns: 0, memory_bytes: 1, wakeups: None, disk_written_bytes: None });
    assert_eq!(processes(&measured)["rows"][0], json!({"pid": 1, "role": "app", "gone": true}));
}

#[test]
fn probes_off_mark_every_probe_unavailable_and_still_report_processes() {
    let measured = Measured {
        seconds: 1,
        wall_ns: 1,
        handover: Ok(json!({"app_pid": 1})),
        probes_error: Some(json!({"code": "unknown_method"})),
        ..Measured::default()
    };
    let report = report(&measured);
    for key in ["frames", "input", "stalls", "layout"] {
        assert_eq!(report[key]["unavailable"], true, "{key}");
        assert_eq!(report[key]["error"]["code"], "unknown_method", "{key}");
    }
    assert!(report["processes"]["rows"].is_array());
    assert!(human(&report).contains("unavailable"));
}

#[test]
fn stall_deltas_keep_maxima_and_settings_as_they_are() {
    let before =
        json!({"count": 2, "long_frames": 5, "max_ms": 80, "threshold_ms": 250, "installed": true});
    let after = json!({"count": 3, "long_frames": 9, "max_ms": 120, "threshold_ms": 250, "installed": true});
    assert_eq!(
        deltas(&before, &after, &["installed", "threshold_ms"]),
        json!({"count": 1.0, "long_frames": 4.0, "max_ms": 120, "threshold_ms": 250, "installed": true})
    );
}

#[test]
fn log_appends_one_line_per_run() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("logs/perf-doctor.jsonl");
    append_line(&path, &json!({"a": 1})).unwrap();
    append_line(&path, &json!({"a": 2})).unwrap();
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"a\":1}\n{\"a\":2}\n");
}

#[test]
fn parse_record_takes_its_window_in_seconds() {
    for text in ["perf doctor --record 60s", "perf doctor --record 60"] {
        let AppCommand::PerfDoctor(command) = parse(&args(text)).unwrap() else { panic!() };
        assert_eq!((command.seconds, command.record, command.log), (60, true, None), "{text}");
    }
}

fn recorded() -> Value {
    json!({
        "recording": false, "window_ms": 60000.0,
        "spans": [
            {"name": "stall.sidebar_rows", "count": 120, "total_ms": 900.0, "max_ms": 40.0, "share_pct": 1.5},
            {"name": "stall.main_task", "detail": "owner=workspace", "count": 3, "total_ms": 300.0, "max_ms": 250.0, "share_pct": 0.5},
        ],
        "stalls_over_100ms": 1,
        "stalls": [{"duration_ms": 250.0, "cpu_ms": 240.0, "task": "workspace.apply",
                    "frames": ["0 CmuxNext SidebarListView.layoutRows() + 12", "1 CmuxNext WorkspaceStore.apply(_:) + 40"]}],
    })
}

#[test]
fn record_names_each_pass_share_and_stall_frames() {
    let measured = Measured { seconds: 60, record: Some(Ok(recorded())), ..Measured::default() };
    let report = report(&measured);
    assert_eq!(report["passes"]["spans"][0]["name"], "stall.sidebar_rows");
    let text = human(&report);
    assert!(text.contains("passes (60000 ms):"), "{text}");
    let sidebar = text.lines().find(|line| line.contains("stall.sidebar_rows")).unwrap();
    assert!(sidebar.contains("1.50%") && sidebar.contains("900 ms"), "{sidebar}");
    assert!(text.contains("stall.main_task owner=workspace"), "{text}");
    assert!(text.contains("stalls over 100 ms: 1"), "{text}");
    assert!(text.contains("250 ms (cpu 240 ms) workspace.apply"), "{text}");
    assert!(text.contains("      0 CmuxNext SidebarListView.layoutRows() + 12"), "{text}");
}

#[test]
fn without_record_there_are_no_passes_and_an_old_app_says_unavailable() {
    let plain = report(&Measured { seconds: 10, ..Measured::default() });
    assert!(plain.get("passes").is_none());
    assert!(!human(&plain).contains("passes"));
    let old = Measured {
        seconds: 10,
        record: Some(Err(json!({"code": "method_not_found"}))),
        ..Measured::default()
    };
    let report = report(&old);
    assert_eq!(report["passes"]["unavailable"], true);
    assert!(human(&report).contains("passes: unavailable:"));
}

#[test]
fn chat_targets_skip_asleep_and_put_new_tab_pages_last() {
    let handover = json!({"chats": [
        {"tab": "n", "machine": "local", "new_tab": true, "frozen": false},
        {"tab": "a", "machine": "local", "new_tab": false, "frozen": false},
        {"tab": "z", "machine": "local", "new_tab": false, "frozen": true},
        {"tab": "", "machine": "local"},
    ]});
    let (targets, skipped) = chat_targets(&handover);
    assert_eq!(targets, vec![json!({"tab": "a", "machine": "local"}), json!({"tab": "n", "machine": "local"})]);
    assert_eq!(skipped, vec![json!({"tab": "z", "machine": "local", "skipped": "asleep"})]);
}

#[test]
fn chat_targets_list_tabs_past_the_limit() {
    let chats: Vec<Value> = (0..MAX_CHAT_CAPTURES + 2).map(|i| json!({"tab": format!("t{i}")})).collect();
    let (targets, skipped) = chat_targets(&json!({ "chats": chats }));
    assert_eq!(targets.len(), MAX_CHAT_CAPTURES);
    assert_eq!(skipped.len(), 2);
    assert_eq!(skipped[0]["skipped"], "over_limit");
}

#[test]
fn chats_sum_tabs_and_rank_components_across_them() {
    let tab = |tab: &str| json!({"tab": tab, "machine": "local"});
    let measured = Measured {
        handover: Ok(json!({})),
        top: 2,
        chats: Some(ChatCaptures {
            seconds: 10,
            captured: vec![
                (tab("a"), Ok(json!({
                    "measured": true, "unmeasured_reason": null, "frames": {"count": 600},
                    "renders": {"commits": 10, "renders": 40, "mounts": 5, "top": [
                        {"component": "Row", "renders": 30, "mounts": 2},
                        {"component": "Scroller", "renders": 10, "mounts": 3},
                    ]},
                    "layout_shift": {"source": "sampled", "count": 3, "frames": 600, "max_px": 12.5, "top": []},
                }))),
                (tab("b"), Ok(json!({
                    "measured": false, "unmeasured_reason": "page_hidden", "frames": {"count": 0},
                    "renders": {"commits": 1, "renders": 8, "mounts": 0, "top": [
                        {"component": "Composer", "renders": 8, "mounts": 0},
                        {"component": "Row", "renders": 4, "mounts": 0},
                    ]},
                    "layout_shift": {"source": "sampled", "count": 1, "frames": 0, "max_px": 20.0, "top": []},
                }))),
                (tab("c"), Err(json!({"code": "conflict", "message": "busy"}))),
            ],
            skipped: vec![json!({"tab": "z", "skipped": "asleep"})],
        }),
        ..Measured::default()
    };
    let report = chats(&measured);
    assert_eq!(report["none_open"], false);
    assert_eq!(report["captured"], 3);
    assert_eq!(report["renders"]["commits"], 11);
    assert_eq!(report["renders"]["renders"], 48);
    assert_eq!(report["renders"]["mounts"], 5);
    assert_eq!(
        report["renders"]["top"],
        json!([
            {"component": "Row", "renders": 34, "mounts": 2, "rerenders": 32},
            {"component": "Scroller", "renders": 10, "mounts": 3, "rerenders": 7},
        ])
    );
    assert_eq!(report["layout_shift"], json!({"count": 4, "max_px": 20.0, "sum": null}));
    assert_eq!(report["tabs"][1]["unmeasured_reason"], "page_hidden");
    assert_eq!(report["tabs"][2]["error"]["code"], "conflict");
    let text = human(&json!({"seconds": 10, "chats": report}));
    assert!(text.contains("a: 10 commits, 40 renders, 5 mounts; 3 layout shifts (max 12.50 px)"), "{text}");
    assert!(text.contains("drew no frames: page_hidden"), "{text}");
    assert!(text.contains("z: asleep while hidden"), "{text}");
    assert!(text.contains("32 rerenders"), "{text}");
}

#[test]
fn chats_say_none_open_instead_of_a_missing_key() {
    let measured = Measured {
        handover: Ok(json!({"chats": []})),
        chats: Some(ChatCaptures { seconds: 10, ..ChatCaptures::default() }),
        ..Measured::default()
    };
    let report = report(&measured);
    assert_eq!(report["chats"]["none_open"], true);
    assert!(report["chats"].get("renders").is_some_and(Value::is_null));
    assert!(human(&report).contains("no chat open"));
    // No handover: unavailable, the keys still there.
    let report = chats(&Measured::default());
    assert_eq!(report["unavailable"], true);
    assert!(report.get("renders").is_some());
}
