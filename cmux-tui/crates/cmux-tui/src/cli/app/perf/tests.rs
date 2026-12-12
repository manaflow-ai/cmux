use std::path::PathBuf;
use std::time::Duration;

use serde_json::json;

use super::compare::{self, Trend, Verdict};
use super::report::{self, Better, Metric, Report};
use super::{Command, SimArgs, ab, host, probe, sim, stats};

fn words(items: &[&str]) -> Vec<String> {
    items.iter().map(|item| (*item).to_owned()).collect()
}

#[test]
fn percentile_is_nearest_rank() {
    let sorted: Vec<f64> = (1..=100).map(f64::from).collect();
    assert_eq!(stats::percentile(&sorted, 50.0), Some(50.0));
    assert_eq!(stats::percentile(&sorted, 95.0), Some(95.0));
    assert_eq!(stats::percentile(&sorted, 99.0), Some(99.0));
    assert_eq!(stats::percentile(&sorted, 0.0), Some(1.0));
    assert_eq!(stats::percentile(&[], 50.0), None);
    assert_eq!(stats::percentile(&[7.0], 99.0), Some(7.0));
}

#[test]
fn summarize_counts_values_over_the_budget_and_drops_non_finite() {
    let summary = stats::summarize(&[4.0, 9.0, 8.0, f64::NAN, 20.0], 8.33).unwrap();
    assert_eq!(summary.count, 4);
    assert_eq!(summary.over, 2);
    assert_eq!(summary.max, 20.0);
    assert_eq!(summary.p50, 8.0);
    assert_eq!(summary.total, 41.0);
    assert!(stats::summarize(&[], 1.0).is_none());
}

#[test]
fn gpu_utilization_takes_the_busiest_device() {
    let text = r#"| "PerformanceStatistics" = {"Device Utilization %"=12,"Renderer Utilization %"=10}
| "PerformanceStatistics" = {"Device Utilization %"=47}"#;
    assert_eq!(host::parse_gpu(text), Some(47.0));
    assert_eq!(host::parse_gpu("nothing"), None);
}

#[test]
fn host_section_averages_the_gpu_samples_or_says_unavailable() {
    let section = host::section(&[10.0, 30.0]);
    assert_eq!(section["gpu_scope"], "host");
    assert_eq!(section["gpu_samples"], 2);
    assert_eq!(section["gpu_avg_pct"], 20.0);
    assert_eq!(section["gpu_peak_pct"], 30.0);
    assert_eq!(host::section(&[])["unavailable"], true);
}

fn metric(key: &str, value: Option<f64>, budget: Option<f64>, better: Better) -> Metric {
    let mut metric = Metric::new(key, "frames", key, "ms").value(value);
    metric.budget = budget;
    metric.better = better;
    metric
}

#[test]
fn trend_ignores_noise_and_respects_direction() {
    assert_eq!(compare::trend(Better::Lower, 10.0, 10.3), Trend::Same);
    assert_eq!(compare::trend(Better::Lower, 10.0, 8.0), Trend::Better);
    assert_eq!(compare::trend(Better::Lower, 10.0, 12.0), Trend::Worse);
    assert_eq!(compare::trend(Better::Higher, 100.0, 200.0), Trend::Better);
    assert_eq!(compare::trend(Better::Lower, 0.0, 0.005), Trend::Same);
}

#[test]
fn verdicts_against_the_budget() {
    let row = |b: Option<f64>, a: Option<f64>, budget: Option<f64>| {
        compare::row(
            Some(&metric("k", b, budget, Better::Lower)),
            Some(&metric("k", a, budget, Better::Lower)),
        )
        .unwrap()
        .verdict
    };
    assert_eq!(row(Some(12.0), Some(7.0), Some(8.33)), Verdict::Fixed);
    assert_eq!(row(Some(7.0), Some(12.0), Some(8.33)), Verdict::Broke);
    assert_eq!(row(Some(5.0), Some(6.0), Some(8.33)), Verdict::Within);
    assert_eq!(row(Some(20.0), Some(30.0), Some(8.33)), Verdict::Over);
    assert_eq!(row(Some(20.0), Some(10.0), None), Verdict::Better);
    assert_eq!(row(Some(10.0), Some(20.0), None), Verdict::Worse);
    assert_eq!(row(Some(10.0), Some(10.0), None), Verdict::Same);
    assert_eq!(row(None, Some(10.0), Some(8.33)), Verdict::Unmeasured);
    let r = compare::row(
        Some(&metric("k", Some(10.0), None, Better::Lower)),
        Some(&metric("k", Some(5.0), None, Better::Lower)),
    )
    .unwrap();
    assert_eq!(r.delta, Some(-5.0));
    assert_eq!(r.change_pct, Some(-50.0));
}

fn report(label: &str, metrics: Vec<Metric>) -> Report {
    Report { label: label.into(), at_ms: Some(1), seconds: Some(10), metrics }
}

#[test]
fn compare_keeps_rows_from_either_report() {
    let before = report(
        "a",
        vec![
            metric("only.before", Some(1.0), None, Better::Lower),
            metric("both", Some(10.0), Some(8.33), Better::Lower),
        ],
    );
    let after = report(
        "b",
        vec![
            metric("both", Some(5.0), Some(8.33), Better::Lower),
            metric("only.after", Some(2.0), None, Better::Lower),
        ],
    );
    let rows = compare::compare(&before, &after);
    let keys: Vec<&str> = rows.iter().map(|r| r.key.as_str()).collect();
    assert_eq!(keys, vec!["both", "only.after", "only.before"]);
    assert_eq!(rows[0].verdict, Verdict::Fixed);
    assert_eq!(rows[1].verdict, Verdict::Unmeasured);
    let text = compare::human(&before, &after, &rows);
    assert!(text.contains("both"));
}

fn doctor() -> serde_json::Value {
    json!({
        "schema": report::DOCTOR_SCHEMA,
        "at_ms": 1_700_000_000_000_u64,
        "seconds": 10,
        "frames": { "frames": 1200, "p50_ms": 8.2, "p95_ms": 9.123_456, "p99_ms": 12.0, "max_ms": 40.0, "missed": 3, "main_p95_ms": 4.0, "main_over_8_3_ms": 1 },
        "input": { "keys": 0 },
        "stalls": { "count": 1, "long_frames": 2, "frames_over_8_3ms": 5, "main_wakes": 900 },
        "layout": { "counters": { "relayout": { "count": 7 } }, "pane_count_flips": 0 },
        "interactions": { "elements": { "sidebar": { "count": 6, "failed": 0, "p50_ms": 2.75, "p95_ms": 31.71 } } },
        "processes": { "cpu_pct_total": 30.0, "memory_bytes_total": 104_857_600, "rows": [
            { "role": "app", "cpu_pct": 20.0, "memory_bytes": 52_428_800, "wakeups_per_s": 100.0, "disk_write_bytes_per_s": 1_048_576 },
            { "role": "daemon", "cpu_pct": 6.0, "memory_bytes": 31_457_280 },
            { "role": "daemon", "cpu_pct": 4.0, "memory_bytes": 20_971_520 },
            { "role": "daemon", "cpu_pct": 50.0, "gone": true },
        ] },
        "host": { "unavailable": true, "error": "no GPU" },
    })
}

#[test]
fn doctor_reports_read_as_numbers_in_section_order() {
    let report = Report::from_doctor("x", &doctor());
    assert_eq!((report.at_ms, report.seconds), (Some(1_700_000_000_000), Some(10)));
    let get = |key: &str| report.metric(key).unwrap_or_else(|| panic!("{key}"));
    let p95 = get("frames.p95_ms");
    assert_eq!(p95.value, Some(9.123));
    assert_eq!(p95.samples, Some(1200));
    assert_eq!(p95.budget, Some(report::FRAME_BUDGET_MS));
    assert_eq!(get("stalls.count").budget, Some(0.0));
    assert_eq!(get("stalls.count").value, Some(1.0));
    assert_eq!(get("layout.relayout").value, Some(7.0));
    assert_eq!(get("layout.pane_count_flips").value, Some(0.0));
    let sidebar = get("interactions.sidebar.p95_ms");
    assert_eq!(sidebar.value, Some(31.71));
    assert!(sidebar.low_n());
    assert_eq!(sidebar.budget, Some(report::RESPONSE_BUDGET_MS));
    assert_eq!(get("processes.memory_mb_total").value, Some(100.0));
    // Per role, summed; a gone row counts for nothing.
    assert_eq!(get("processes.daemon.cpu_pct").value, Some(10.0));
    assert_eq!(get("processes.daemon.memory_mb").value, Some(50.0));
    assert_eq!(get("processes.daemon.wakeups_per_s").value, None);
    assert_eq!(get("processes.app.disk_write_mb_per_s").value, Some(1.0));
    // No keys typed, no GPU: no numbers for either.
    assert!(report.metrics.iter().all(|m| !m.key.starts_with("input.")));
    assert!(report.metrics.iter().all(|m| !m.key.starts_with("host.")));
    let mut groups: Vec<&str> = report.metrics.iter().map(|m| m.group.as_str()).collect();
    groups.dedup();
    assert_eq!(groups, ["frames", "stalls", "layout", "interactions", "processes"]);
    let mut with_gpu = doctor();
    with_gpu["host"] = host::section(&[40.0]);
    let report = Report::from_doctor("y", &with_gpu);
    assert_eq!(report.metric("host.gpu_peak_pct").unwrap().value, Some(40.0));
}

#[test]
fn load_reads_a_report_its_envelope_or_a_log_and_checks_the_schema() {
    let dir = std::env::temp_dir().join(format!("cmux-perf-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let raw = doctor().to_string();
    let expected = Report::from_doctor("before", &doctor());
    for text in [
        raw.clone(),
        json!({ "ok": true, "result": doctor() }).to_string(),
        format!("{{\"schema\":\"other\"}}\n{raw}\nnot json\n"),
    ] {
        let path = dir.join("before.json");
        std::fs::write(&path, &text).unwrap();
        assert_eq!(report::load(&path).unwrap(), expected, "{text}");
    }
    let bad = dir.join("bad.json");
    std::fs::write(&bad, r#"{"schema":"other"}"#).unwrap();
    assert!(report::load(&bad).is_err());
    assert!(report::load(&dir.join("missing.json")).is_err());
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn compare_reads_two_doctor_reports() {
    let mut after = doctor();
    after["frames"]["p95_ms"] = json!(7.5);
    let before = Report::from_doctor("before", &doctor());
    let after = Report::from_doctor("after", &after);
    let rows = compare::compare(&before, &after);
    let p95 = rows.iter().find(|row| row.key == "frames.p95_ms").unwrap();
    assert_eq!(p95.verdict, Verdict::Fixed);
    let json = compare::report_json(&before, &after, &rows);
    assert_eq!(json["before"]["label"], "before");
    assert_eq!(json["after"]["seconds"], 10);
    assert!(compare::human(&before, &after, &rows).contains("frame interval p95"));
}

#[test]
fn perf_parse_accepts_each_verb() {
    let Command::Profile(profile) = super::parse(&words(&["profile"])).unwrap() else { panic!() };
    assert_eq!(profile.seconds, super::DEFAULT_PROFILE_SECONDS);
    assert_eq!(profile.out, None);
    assert_eq!(profile.label, None);
    assert!(!profile.probe);
    assert_eq!(profile.probe_samples, super::DEFAULT_PROBE_SAMPLES);
    let Command::Profile(profile) = super::parse(&words(&[
        "profile",
        "--seconds",
        "12",
        "--out",
        "report.json",
        "--label",
        "loaded",
        "--probe-samples",
        "40",
    ]))
    .unwrap() else {
        panic!()
    };
    assert_eq!(profile.seconds, 12);
    assert_eq!(profile.out, Some(PathBuf::from("report.json")));
    assert_eq!(profile.label.as_deref(), Some("loaded"));
    assert!(profile.probe);
    assert_eq!(profile.probe_samples, 40);
    assert_eq!(
        super::parse(&words(&["compare", "a.json", "b.json"])).unwrap(),
        Command::Compare { before: "a.json".into(), after: "b.json".into() }
    );
    let Command::Ab(ab) = super::parse(&words(&["ab", "--patch", "abc123", "--rollback"])).unwrap()
    else {
        panic!()
    };
    assert_eq!(ab.patch, "abc123");
    assert!(ab.rollback);
    assert_eq!(ab.seconds, super::super::perf_doctor::DEFAULT_SECONDS);
    assert_eq!(ab.probe, None);
    assert!(!ab.unsigned_daemon && !ab.allow_partial);
    let Command::Ab(ab) = super::parse(&words(&[
        "ab",
        "--patch",
        "abc",
        "--unsigned-daemon",
        "--allow-partial",
        "--probe-samples",
        "40",
    ]))
    .unwrap() else {
        panic!()
    };
    assert!(ab.unsigned_daemon && ab.allow_partial);
    assert_eq!(ab.probe, Some(40));
    let Command::Ab(ab) = super::parse(&words(&["ab", "--patch", "abc", "--probe"])).unwrap()
    else {
        panic!()
    };
    assert_eq!(ab.probe, Some(super::DEFAULT_PROBE_SAMPLES));
    let Command::Ab(ab) =
        super::parse(&words(&["ab", "--patch", "abc", "--probe-samples", "30"])).unwrap()
    else {
        panic!()
    };
    assert_eq!(ab.probe, Some(super::DEFAULT_PROBE_SAMPLES));
    assert_eq!(
        super::parse(&words(&["sim", "--profile", "unreasonable", "--events", "10000"])).unwrap(),
        Command::Sim(SimArgs {
            profile: "unreasonable".into(),
            seconds: super::DEFAULT_SIM_SECONDS,
            build_seconds: super::DEFAULT_SIM_BUILD_SECONDS,
            events: Some(10_000),
            shape: None,
            scale: 1,
        })
    );
}

/// The argv the Dev Knobs' Fake Agents start (cmux-config dev_knobs.rs `Plan::new`): the global
/// `--app-socket` after the verb, the knob's largest scale and a day's `--seconds`, the most taken.
#[test]
fn the_dev_knobs_sim_argv_parses() {
    let argv = words(&[
        "app",
        "perf",
        "sim",
        "--app-socket",
        "/tmp/cmux-dev.sock",
        "--profile",
        "unreasonable",
        "--scale",
        "20",
        "--seconds",
        "86400",
    ]);
    let (global, command) = crate::cli::parse_globals(&argv).ok().expect("the globals parse");
    assert_eq!(global.app_socket.as_deref(), Some(std::path::Path::new("/tmp/cmux-dev.sock")));
    assert_eq!(command[..3], words(&["app", "perf", "sim"])[..]);
    assert_eq!(
        super::parse(&command[2..]).unwrap(),
        Command::Sim(SimArgs {
            profile: "unreasonable".into(),
            seconds: 86_400,
            build_seconds: super::DEFAULT_SIM_BUILD_SECONDS,
            events: None,
            shape: None,
            scale: 20,
        })
    );
    assert!(super::parse(&words(&["sim", "--seconds", "86401"])).is_err());
}

#[test]
fn probe_option_is_off_unless_asked() {
    assert_eq!(super::probe_option(false, None).unwrap(), None);
    assert_eq!(super::probe_option(true, None).unwrap(), Some(super::DEFAULT_PROBE_SAMPLES));
    assert_eq!(super::probe_option(false, Some("30")).unwrap(), Some(super::DEFAULT_PROBE_SAMPLES));
    assert_eq!(super::probe_option(false, Some("40")).unwrap(), Some(40));
    assert!(super::probe_option(true, Some("0")).is_err());
    assert!(super::probe_option(true, Some("501")).is_err());
    assert!(super::probe_option(true, Some("x")).is_err());
}

#[test]
fn ab_records_rollback_failure_and_preserves_earlier_failures() {
    for result in [Ok((1, String::new(), "rollback failed".into())), Err("spawn failed".into())] {
        let mut steps = Vec::new();
        assert!(ab::record_hot_apply(&mut steps, "apply", Ok((0, "{}".into(), String::new()))));
        assert!(!ab::record_hot_apply(&mut steps, "rollback", result));
        let rollback = steps.last().unwrap();
        assert_eq!(rollback["ok"], false);
        assert_eq!(rollback["detail"]["exit"], 1);
        assert_eq!(ab::result_status(&steps), 1);
    }
    let mut steps = vec![json!({ "step": "doctor after", "ok": false })];
    assert!(ab::record_hot_apply(&mut steps, "rollback", Ok((0, "{}".into(), String::new()))));
    assert_eq!(ab::result_status(&steps), 1);
    assert_eq!(ab::result_status(&[json!({ "step": "rollback", "ok": true })]), 0);
}

#[test]
fn perf_parse_refuses_bad_input() {
    for bad in [
        &["ab", "--patch", "x", "--probe-samples", "0"][..],
        &["ab", "--patch", "x", "--probe-samples", "501"],
        &["ab", "--patch", "x", "--probe-samples", "x"],
        &["ab", "--patch", "x", "--seconds", "0"],
        &["compare", "a.json"],
        &["compare", "a", "b", "c"],
        &["ab"],
        &["ab", "--patch", ""],
        &["sim", "--profile", "nope-not-a-profile"],
        &["sim", "--events", "0"],
        &["sim", "--events", "2000000"],
        &["sim", "--scale", "0"],
        &["sim", "--scale", "101"],
        &["sim", "--build-seconds", "0"],
        &["sim", "--build-seconds", "3601"],
        &["profile", "--seconds", "0"],
        &["profile", "--seconds", "601"],
        &["profile", "--probe-samples", "0"],
        &["profile", "--probe-samples", "501"],
        &["profile", "--probe-samples", "x"],
        &["bogus"],
        &[],
    ] {
        assert!(super::parse(&words(bad)).is_err(), "{bad:?}");
    }
}

#[test]
fn builtin_shapes_parse_and_both_profiles_are_known() {
    let mut names = sim::builtin_profiles();
    names.sort();
    assert_eq!(names, vec!["baseline", "unreasonable"]);
    for name in &names {
        assert!(sim::is_known_profile(name));
        let shape = sim::load_shape(&SimArgs {
            profile: name.clone(),
            seconds: 1,
            build_seconds: 1,
            events: None,
            shape: None,
            scale: 1,
        });
        let (shape, _) = shape.unwrap();
        assert_eq!(shape.burst_lines, 10_000);
        assert!(shape.workspaces > 0 && !shape.churn.is_empty());
        assert!(shape.busy_command.contains("{sleep}"));
        assert!(shape.agent_command.contains("{name}"));
        assert!(shape.burst_command.contains("{lines}"));
    }
    assert!(!sim::is_known_profile("../etc"));
}

#[test]
fn bare_shape_files_fill_defaults() {
    let shape = sim::parse_shape(r#"{"workspaces": 2}"#, "any").unwrap();
    assert_eq!(shape.workspaces, 2);
    assert_eq!(shape.busy_terminals, sim::Shape::default().busy_terminals);
    assert!(sim::parse_shape(r#"{"profiles": {"a": {}}}"#, "b").is_none());
    assert!(sim::parse_shape("not json", "a").is_none());
}

#[test]
fn burst_lines_split_evenly() {
    assert_eq!(sim::burst_split(10_000, 3), vec![3334, 3333, 3333]);
    assert_eq!(sim::burst_split(10_000, 3).iter().sum::<u64>(), 10_000);
    assert_eq!(sim::burst_split(2, 5), vec![1, 1]);
    assert!(sim::burst_split(10, 0).is_empty());
}

#[test]
fn roles_are_busy_then_agents_then_idle() {
    let shape = sim::Shape { busy_terminals: 2, agents: 1, ..sim::Shape::default() };
    assert_eq!(
        sim::roles(&shape, 4),
        vec![sim::Role::Busy, sim::Role::Busy, sim::Role::Agent(1), sim::Role::Idle]
    );
    assert_eq!(
        sim::command("{name} {sleep}", &[("name", "a".into()), ("sleep", "0.1".into())]),
        "a 0.1"
    );
}

#[test]
fn sim_panes_skip_docks() {
    let topology = json!({ "workspaces": [{ "id": "w", "screens": [{ "panes": [
        { "id": "p1", "tabs": [{ "id": "t1", "kind": "terminal" }] },
        { "id": "d", "dock": true, "tabs": [] },
    ] }] }] });
    let panes = sim::panes(&topology, "w");
    assert_eq!(panes.len(), 1);
    assert_eq!(panes[0].0, "p1");
    assert_eq!(panes[0].1, vec![("t1".to_owned(), "terminal".to_owned())]);
    assert!(sim::panes(&topology, "other").is_empty());
}

#[test]
fn ab_plan_and_repo() {
    let plan = ab::parse_plan("progress\n{\"sha\":\"x\",\"parts\":[\"web\",\"rust\"],\"left\":{\"swift\":[\"Foo.swift signature\"]}}\n").unwrap();
    assert_eq!(plan.parts, vec!["web", "rust"]);
    assert_eq!(plan.left, vec![("swift".to_owned(), "Foo.swift signature".to_owned())]);
    assert_eq!(plan.excluded, vec!["swift: Foo.swift signature"]);
    assert!(ab::parse_plan("no json").is_none());
    let here = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let repo = ab::find_repo(&here).expect("this crate lives in a cmux checkout");
    assert!(repo.join("scripts/cmux-next/hot-apply.py").is_file());
}

const BASELINE_CAPTURE: &str = include_str!("captures/baseline.json");

#[test]
fn the_baseline_fixture_is_loaded_as_a_capture() {
    let raw: serde_json::Value = serde_json::from_str(BASELINE_CAPTURE).unwrap();
    assert_eq!(raw["schema"], sim::CAPTURE_SCHEMA);
    let shape = sim::parse_shape(BASELINE_CAPTURE, "baseline").unwrap();
    assert_eq!(shape.workspaces, 200);
    assert_eq!(shape.panes_per_workspace.len(), 200);
    let listed: Vec<usize> = raw["panes_per_workspace"]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| n.as_u64().unwrap() as usize)
        .collect();
    assert_eq!(shape.panes_per_workspace, listed);
    assert_eq!(shape.busy_terminals, 0);
    assert_eq!(shape.agents, 32, "streaming chats run as fake agent terminals");
    assert_eq!(shape.browsers, 12);
    assert_eq!(shape.burst_lines, 10_000);
    // A workspace the capture lists with no pane still gets the one it opens with.
    assert_eq!(sim::panes_in(&shape, 0), 1);
    assert_eq!(sim::panes_in(&shape, 2), 3);
    // The built-in baseline profile is that capture.
    let builtin = sim::load_shape(&SimArgs {
        profile: "baseline".into(),
        seconds: 1,
        build_seconds: 1,
        events: None,
        shape: None,
        scale: 1,
    })
    .unwrap()
    .0;
    assert_eq!(builtin.workspaces, shape.workspaces);
    assert_eq!(builtin.panes_per_workspace, shape.panes_per_workspace);
    assert_eq!((builtin.busy_terminals, builtin.agents, builtin.browsers), (0, 32, 12));
}

#[test]
fn scale_and_unreasonable_multiply_the_capture() {
    let load = |profile: &str, scale: usize| {
        sim::load_shape(&SimArgs {
            profile: profile.into(),
            seconds: 1,
            build_seconds: 1,
            events: None,
            shape: None,
            scale,
        })
        .unwrap()
        .0
    };
    let tripled = load("baseline", 3);
    assert_eq!(tripled.workspaces, 600);
    assert_eq!(tripled.panes_per_workspace.len(), 600);
    assert_eq!((tripled.agents, tripled.browsers), (96, 36));
    assert_eq!(tripled.burst_lines, 10_000, "the burst stays 10,000 events at once");
    let unreasonable = load("unreasonable", 1);
    assert_eq!(unreasonable.workspaces, 200 * 4);
    assert_eq!(unreasonable.busy_terminals, 32);
    assert_eq!((unreasonable.agents, unreasonable.browsers), (128, 48));
    assert_eq!((unreasonable.burst_lines, unreasonable.burst_every_s), (10_000, 5));
    assert_eq!(load("unreasonable", 2).workspaces, 200 * 8);
    let parsed = super::parse(&words(&["sim", "--scale", "5"])).unwrap();
    assert!(matches!(parsed, Command::Sim(SimArgs { scale: 5, .. })));
}

#[test]
fn sim_run_window_starts_when_the_build_ends() {
    use std::time::{Duration, Instant};
    let t0 = Instant::now();
    let mut phases = sim::Phases::new(t0, Duration::from_secs(180));
    assert!(!phases.running(t0), "no run before the build ends");
    assert_eq!(phases.build_until, t0 + Duration::from_secs(180));
    // A 150 s build does not eat a 120 s run: the run ends 120 s after the build.
    let built = t0 + Duration::from_secs(150);
    phases.start_run(built, 120);
    assert_eq!(phases.run_until, Some(built + Duration::from_secs(120)));
    assert!(phases.running(built + Duration::from_secs(119)));
    assert!(!phases.running(built + Duration::from_secs(120)));
    assert_eq!(phases.build_time(built + Duration::from_secs(60)), Duration::from_secs(150));
    assert_eq!(phases.run_time(built + Duration::from_secs(60)), Duration::from_secs(60));
}

#[test]
fn pty_cap_keeps_headroom_free() {
    use super::pty::{self, Pool};
    // macOS default pool, 200 already in use by other sessions.
    assert_eq!(pty::cap(Pool { max: 511, in_use: Some(200) }, 64), 247);
    // In use unknown: only the headroom below the pool.
    assert_eq!(pty::cap(Pool { max: 511, in_use: None }, 64), 447);
    // A pool already nearly full gives no terminals rather than wrapping.
    assert_eq!(pty::cap(Pool { max: 511, in_use: Some(500) }, 64), 0);
    assert!(pty::is_pty_slave("ttys012"));
    assert!(!pty::is_pty_slave("ttys"));
    assert!(!pty::is_pty_slave("ttyp0"));
    assert!(!pty::is_pty_slave("ttys01a"));
}

#[test]
fn sim_shape_is_trimmed_to_the_terminal_cap() {
    let shape = sim::Shape {
        workspaces: 3,
        panes_per_workspace: vec![4, 4, 4],
        extra_tabs_per_pane: 1,
        ..sim::Shape::default()
    };
    assert_eq!(sim::terminals_in(&shape), 24);
    assert_eq!(sim::cap_terminals(shape.clone(), 24), shape);
    let capped = sim::cap_terminals(shape.clone(), 13);
    // 4 panes x 2 terminals, then 2 panes (4 terminals) fit; the third workspace is not made.
    assert_eq!(capped.workspaces, 2);
    assert_eq!(capped.panes_per_workspace, vec![4, 2]);
    assert_eq!(sim::terminals_in(&capped), 12);
    assert_eq!(sim::cap_terminals(shape, 1).workspaces, 0);
    // The unreasonable profile's build fits a nearly full macOS pool.
    let (unreasonable, _) = sim::load_shape(&SimArgs {
        profile: "unreasonable".into(),
        seconds: 1,
        build_seconds: 1,
        events: None,
        shape: None,
        scale: 1,
    })
    .unwrap();
    let capped = sim::cap_terminals(unreasonable, 447);
    assert!(sim::terminals_in(&capped) <= 447);
}

#[test]
fn ab_refuses_a_plan_that_leaves_files_out() {
    let plan = ab::parse_plan(
        r#"{"parts":["rust"],"left":{"Swift, resources and manifests":["Sources/A.swift","Sources/B.swift"],"web ABI":"needs ABI 7"}}"#,
    )
    .unwrap();
    let refused = ab::partial_refusal(&plan, false).expect("part of the patch is left out");
    assert_eq!(
        refused,
        [
            "Swift, resources and manifests: Sources/A.swift",
            "Swift, resources and manifests: Sources/B.swift",
            "web ABI: needs ABI 7",
        ]
    );
    assert!(ab::partial_refusal(&plan, true).is_none(), "--allow-partial takes the live part");
    // All of it live: nothing to refuse.
    let whole = ab::parse_plan(r#"{"parts":["web","rust"],"left":{}}"#).unwrap();
    assert!(ab::partial_refusal(&whole, false).is_none());
    // Nothing live is the nothing-live stop, not a partial refusal.
    let none = ab::parse_plan(r#"{"parts":[],"left":{"swift":["A.swift"]}}"#).unwrap();
    assert!(ab::partial_refusal(&none, false).is_none());
}

#[test]
fn probe_takes_its_samples_after_a_warmup_round() {
    assert_eq!(super::DEFAULT_PROBE_SAMPLES, 30);
    // 30 samples: one warmup round, then 15 rounds of two.
    assert_eq!(probe::probe_rounds(30), 16);
    assert_eq!(probe::probe_rounds(1), 2);
    let window = Duration::from_secs(16);
    assert_eq!(probe::round_due(0, 16, window), Duration::ZERO);
    assert_eq!(probe::round_due(8, 16, window), Duration::from_secs(8));
    assert!(probe::round_due(15, 16, window) < window);
}

#[test]
fn probe_summary_drops_warmup_and_gives_p50_beside_p95() {
    // A live run's sidebar: one 31.71 ms outlier among five ~2.6 ms samples.
    let sidebar = [31.71, 2.35, 2.84, 2.81, 2.45, 2.75];
    let mut interactions: Vec<probe::Interaction> = sidebar
        .iter()
        .map(|&ms| probe::Interaction { element: "sidebar", ms, ok: true, warmup: false })
        .collect();
    interactions.push(probe::Interaction { element: "sidebar", ms: 400.0, ok: true, warmup: true });
    interactions.push(probe::Interaction { element: "tab", ms: 500.0, ok: false, warmup: false });
    let summary =
        probe::summary(&interactions, 6, 4, Duration::from_secs(12), Duration::from_secs(10), 0);
    assert_eq!(summary["extended"], true);
    assert_eq!(summary["rounds"], 4);
    let row = &summary["elements"]["sidebar"];
    // Six samples: the "p95" is the max, and it is marked low-n.
    assert_eq!(row["count"], 6);
    assert_eq!(row["p95_ms"], 31.71);
    assert_eq!(row["p50_ms"], 2.75);
    assert_eq!(row["low_n"], true);
    let tab = &summary["elements"]["tab"];
    assert_eq!((tab["count"].as_u64(), tab["failed"].as_u64()), (Some(0), Some(1)));
    assert!(tab.get("p95_ms").is_none());
    assert!(summary["elements"].get("palette").is_none(), "an element never driven has no row");
    // The report reads it back, low-n and all.
    let metrics = report::metrics(&json!({ "interactions": summary }));
    let p95 = metrics.iter().find(|m| m.key == "interactions.sidebar.p95_ms").unwrap();
    assert!(p95.low_n());
    assert_eq!(p95.samples, Some(6));
    let at = |key: &str| metrics.iter().position(|m| m.key == key).unwrap();
    assert_eq!(at("interactions.sidebar.p50_ms") + 1, at("interactions.sidebar.p95_ms"));
    assert_eq!(metrics[at("interactions.tab.failed")].value, Some(1.0));
    // Thirty samples are enough.
    let many: Vec<_> = (0..30)
        .map(|i| probe::Interaction {
            element: "sidebar",
            ms: if i == 0 { 31.71 } else { 2.5 },
            ok: true,
            warmup: false,
        })
        .collect();
    let summary =
        probe::summary(&many, 30, 16, Duration::from_secs(10), Duration::from_secs(10), 2);
    assert_eq!(summary["extended"], false);
    assert_eq!(summary["elements"]["sidebar"]["low_n"], false);
    assert_eq!(
        summary["elements"]["sidebar"]["p95_ms"], 2.5,
        "one outlier in 30 no longer decides the p95"
    );
    assert!(stats::low_n(19) && !stats::low_n(20));
}

#[test]
fn compare_gives_low_n_rows_no_fixed_or_broke() {
    let m = |value: f64, samples: usize| {
        metric("interactions.sidebar.p95_ms", Some(value), Some(16.67), Better::Lower)
            .samples(Some(samples))
    };
    // The false BROKE: 2.6 ms before, one 31.71 ms outlier after, six samples each.
    let row = compare::row(Some(&m(2.6, 6)), Some(&m(31.71, 6))).unwrap();
    assert_eq!(row.verdict, Verdict::LowN);
    assert!(row.low_n);
    assert_eq!(row.samples, (Some(6), Some(6)));
    let row = compare::row(Some(&m(31.71, 30)), Some(&m(2.6, 6))).unwrap();
    assert_eq!(row.verdict, Verdict::LowN, "one low-n side is enough");
    let row = compare::row(Some(&m(2.6, 30)), Some(&m(31.71, 30))).unwrap();
    assert_eq!(row.verdict, Verdict::Broke);
    // A report without counts (older ones) is judged as before.
    let row = compare::row(
        Some(&metric("k", Some(2.6), Some(16.67), Better::Lower)),
        Some(&metric("k", Some(31.71), Some(16.67), Better::Lower)),
    )
    .unwrap();
    assert_eq!(row.verdict, Verdict::Broke);
    let before = report("a", vec![m(2.6, 6)]);
    let after = report("b", vec![m(31.71, 6)]);
    let messages = &crate::localization::catalog().app_control.perf;
    let rows = compare::compare(&before, &after);
    assert!(rows.iter().all(|row| row.verdict == Verdict::LowN));
    let text = compare::human(&before, &after, &rows);
    let detail = super::fill(
        messages.verdict_low_n_detail,
        &[("before", "6".to_owned()), ("after", "6".to_owned())],
    );
    assert!(text.contains(&detail), "{text}");
}
