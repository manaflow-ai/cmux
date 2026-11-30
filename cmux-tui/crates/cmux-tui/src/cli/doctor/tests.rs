use serde_json::{Value, json};

use super::report::{self, Inputs};
use super::{Command, civil_from_days, parse};

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

/// Two 10 s windows of `perf.counters`, the sidebar rows pass the main thread's biggest user.
fn perf() -> Value {
    json!({"window_s": 10, "capacity": 360, "samples": [
        {"seq": 1, "wall_ms": 10000.0, "main_cpu_ms": 1200.0, "main_longest_gap_ms": 40.0,
         "main_gaps_over_8_3ms": 30, "main_gaps_over_16_7ms": 6, "main_wakes": 900,
         "passes": {"stall.sidebar_rows": {"count": 40, "total_ms": 480.0, "max_ms": 31.0},
                    "stall.chat_layout": {"count": 10, "total_ms": 60.0, "max_ms": 9.0}},
         "processes": []},
        {"seq": 2, "wall_ms": 10000.0, "main_cpu_ms": 800.0, "main_longest_gap_ms": 75.0,
         "main_gaps_over_8_3ms": 10, "main_gaps_over_16_7ms": 2, "main_wakes": 600,
         "passes": {"stall.sidebar_rows": {"count": 20, "total_ms": 320.0, "max_ms": 44.0}},
         "processes": [{"pid": 100, "kind": "app", "name": "cmux NEXT", "cpu_ms": 9000.0, "wakeups": 1234, "footprint_mb": 812.5}]}
    ]})
}

fn hangs() -> Value {
    json!({"installed": true, "count": 3, "over_100ms": 2, "over_250ms": 1, "max_ms": 310.0,
        "total_ms": 520.0, "main_thread_busy_share": 0.09, "records": [
        {"duration_ms": 90.0, "cpu_ms": 80.0, "frames": [{"symbol": "small"}]},
        {"duration_ms": 310.0, "cpu_ms": 300.0, "verdict": "busy", "task_owner": "sidebar",
         "frames": [{"symbol": "SidebarRows.layout"}, {"symbol": null, "image": "CmuxNext", "image_offset": 4096.0}]},
        {"duration_ms": 120.0, "cpu_ms": 100.0, "frames": []}
    ]})
}

const PS: &str = "    1     0   1000   0:10.00   0.0 /sbin/launchd
  100     1 500000  12:30.50  25.0 /Applications/cmux NEXT.app/Contents/MacOS/cmux NEXT
  101   100 200000   1:00.00   8.5 /Applications/cmux NEXT.app/Contents/Frameworks/cmux Helper (Renderer).app/Contents/MacOS/cmux Helper (Renderer)
  102   101  10000   0:01.00   0.1 /Users/someone/bin/child
  200     1  99999 1-00:00:00 99.0 /usr/bin/unrelated
";

fn inputs() -> Inputs {
    Inputs {
        generated_at: "2026-11-30T23:00:00Z".into(),
        identify: Some(json!({"pid": 100, "version": "0.1.0"})),
        doctor: Some(Ok(json!({"pid": 100, "uptime_s": 3600,
            "build": {"version": "0.2.0", "commit": "abc123", "channel": "nightly"},
            "counts": {"windows": 1, "workspaces": 4, "chats": 7, "machines": 2},
            "caches": [{"name": "sidebar.rows", "hits": 90, "misses": 10, "entries": 50}]}))),
        hangs: Some(Ok(hangs())),
        perf: Some(Ok(perf())),
        chat_frames: Some(Ok(
            json!({"visible_chat": {"frames": 1200, "window_s": 300, "p50_ms": 8.3, "p95_ms": 16.6, "over_budget": 12}}),
        )),
        ps: Some(PS.into()),
        app_pid: Some(100),
    }
}

#[test]
fn parses_flags() {
    assert_eq!(parse(&words("")).unwrap(), Some(Command { json: false, bundle: None }));
    assert_eq!(parse(&words("--json")).unwrap(), Some(Command { json: true, bundle: None }));
    assert_eq!(
        parse(&words("--bundle")).unwrap(),
        Some(Command { json: false, bundle: Some(None) })
    );
    assert_eq!(
        parse(&words("--bundle out.json --json")).unwrap(),
        Some(Command { json: true, bundle: Some(Some("out.json".into())) })
    );
    assert_eq!(parse(&words("--help")).unwrap(), None);
    assert!(parse(&words("--nope")).is_err());
}

/// The point of the command: the sidebar rows pass's share of the main thread, read from the
/// app's counters with no dSYM step.
#[test]
fn ranks_passes_by_main_thread_ms_with_share() {
    let built = report::build(&inputs());
    let passes = built["passes"].as_array().unwrap();
    assert_eq!(passes[0]["name"], "stall.sidebar_rows");
    assert_eq!(passes[0]["count"], 60);
    assert_eq!(passes[0]["total_ms"], 800.0);
    assert_eq!(passes[0]["max_ms"], 44.0);
    assert_eq!(passes[0]["share"], 0.4); // 800 of 2000 main-thread CPU ms
    assert_eq!(passes[1]["name"], "stall.chat_layout");
    assert_eq!(built["main_thread"]["busy_share"], 0.1);
    assert!(report::table(&built).contains("stall.sidebar_rows"));
    assert!(report::table(&built).contains("40.0%"));
}

#[test]
fn worst_stalls_first_with_symbol_names() {
    let built = report::build(&inputs());
    let worst = built["stalls"]["worst"].as_array().unwrap();
    assert_eq!(worst[0]["duration_ms"], 310.0);
    assert_eq!(worst[0]["verdict"], "busy");
    assert_eq!(worst[0]["frames"], json!(["SidebarRows.layout", "CmuxNext+0x1000"]));
    assert_eq!(worst[1]["duration_ms"], 120.0);
    assert_eq!(built["stalls"]["over_250ms"], 1);
}

#[test]
fn frames_by_surface() {
    let built = report::build(&inputs());
    let frames = built["frames"].as_array().unwrap();
    assert_eq!(frames[0]["surface"], "main thread");
    assert_eq!(frames[0]["over_16_7ms"], 8);
    assert_eq!(frames[0]["over_8_3ms"], 40);
    assert_eq!(frames[0]["max_ms"], 75.0);
    assert_eq!(frames[1]["surface"], "visible chat");
    assert_eq!(frames[1]["over_16_7ms"], 12);
}

#[test]
fn processes_are_the_app_tree_by_cpu() {
    let built = report::build(&inputs());
    let processes = built["processes"].as_array().unwrap();
    let pids: Vec<u64> = processes.iter().map(|p| p["pid"].as_u64().unwrap()).collect();
    assert_eq!(pids, vec![100, 101, 102]);
    assert_eq!(processes[0]["kind"], "app");
    assert_eq!(processes[0]["name"], "cmux NEXT");
    assert_eq!(processes[0]["footprint_mb"], 812.5);
    assert_eq!(processes[0]["cpu_s"], 750.5);
    assert_eq!(processes[1]["kind"], "cef-renderer");
    assert_eq!(processes[1]["rss_mb"], 195.3);
}

#[test]
fn ps_time_forms() {
    let rows = report::parse_ps("5 1 10 1-02:03:04 1.5 a\n6 1 10 03:04.50 0.0 b c\nbad line\n");
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].cpu_s, 86_400.0 + 2.0 * 3600.0 + 3.0 * 60.0 + 4.0);
    assert_eq!(rows[1].cpu_s, 184.5);
    assert_eq!(rows[1].name, "b c");
}

#[test]
fn caches_get_hit_rates_and_build_counts() {
    let built = report::build(&inputs());
    assert_eq!(built["caches"][0]["hit_rate"], 0.9);
    assert_eq!(built["counts"]["chats"], 7);
    assert_eq!(built["build"]["commit"], "abc123");
    assert_eq!(built["build"]["version"], "0.2.0"); // app.doctor wins over identify
    assert_eq!(built["schema"], report::SCHEMA);
}

/// An app without `perf.counters` or `app.doctor` (an older build) still reports what it has,
/// and says what it could not read.
#[test]
fn older_app_fills_what_it_can() {
    let mut inputs = inputs();
    inputs.perf = Some(Err("missing".into()));
    inputs.doctor = Some(Err("missing".into()));
    let built = report::build(&inputs);
    assert_eq!(built["passes"], json!([]));
    assert_eq!(built["main_thread"]["busy_share"], 0.09);
    assert_eq!(built["build"]["version"], "0.1.0");
    assert_eq!(built["sources"]["perf.counters"], "missing");
    assert_eq!(built["sources"]["app.hangs"], "ok");
    let table = report::table(&built);
    assert!(table.contains("perf.counters: missing"), "{table}");
}

#[test]
fn bundle_redacts_secrets_and_home_paths() {
    assert_eq!(report::scrub_text("token ghp_abcdef here"), "token [redacted] here");
    assert_eq!(report::scrub_text("/Users/someone/Projects/x"), "~/Projects/x");
    assert_eq!(report::scrub_text("Bearer"), "Bearer");
    assert_eq!(report::scrub_text(&"a".repeat(40)), "[redacted]");
    assert_eq!(report::scrub_text("stall.sidebar_rows"), "stall.sidebar_rows");
    let redacted = report::redact(&json!({"name": "/home/someone/x", "n": 1}));
    assert_eq!(redacted, json!({"name": "~/x", "n": 1, "redacted": true}));
}

#[test]
fn dates() {
    assert_eq!(civil_from_days(0), (1970, 1, 1));
    assert_eq!(civil_from_days(20_787), (2026, 11, 30));
}

/// The CLI and the app name `app.doctor` the same (AppDoctorControl.swift).
#[test]
fn method_name_matches_the_app() {
    assert_eq!(super::super::app::APP_DOCTOR_METHOD, "app.doctor");
    let swift = include_str!(
        "../../../../../../Packages/macOS/CmuxNext/Sources/CmuxNextControl/Diagnostics/AppDoctorControl.swift"
    );
    assert!(swift.contains("\"app.doctor\""));
}
