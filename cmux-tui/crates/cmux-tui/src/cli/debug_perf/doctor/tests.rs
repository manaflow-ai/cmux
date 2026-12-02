use serde_json::{Value, json};

use super::report::{self, Inputs};
use super::{APP_DOCTOR_METHOD, Command, civil_from_days, parse};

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
         "named": {"app.line_transport.readers_max": {"unit": "threads", "kind": "max", "value": 3},
                   "app.line_transport.decode_us": {"unit": "us", "kind": "sum", "value": 1500},
                   "app.sidebar_reply.reloads": {"unit": "count", "kind": "count", "value": 30},
                   "app.sidebar_reply.hash_hits": {"unit": "count", "kind": "count", "value": 20},
                   "app.sidebar_reply.version_hits": {"unit": "count", "kind": "count", "value": 4}},
         "processes": []},
        {"seq": 2, "wall_ms": 10000.0, "main_cpu_ms": 800.0, "main_longest_gap_ms": 75.0,
         "main_gaps_over_8_3ms": 10, "main_gaps_over_16_7ms": 2, "main_wakes": 600,
         "passes": {"stall.sidebar_rows": {"count": 20, "total_ms": 320.0, "max_ms": 44.0}},
         "named": {"app.line_transport.readers_max": {"unit": "threads", "kind": "max", "value": 2},
                   "app.line_transport.decode_us": {"unit": "us", "kind": "sum", "value": 700},
                   "app.sidebar_reply.reloads": {"unit": "count", "kind": "count", "value": 10},
                   "app.sidebar_reply.hash_hits": {"unit": "count", "kind": "count", "value": 6},
                   "app.sidebar_reply.version_hits": {"unit": "count", "kind": "count", "value": 0}},
         "processes": [{"pid": 101, "kind": "cef-renderer", "name": "cmux Helper (Renderer)", "cpu_ms": 200.0, "wakeups": 50, "footprint_mb": 300.0},
                       {"pid": 100, "kind": "app", "name": "cmux NEXT", "cpu_ms": 600.0, "wakeups": 1234, "footprint_mb": 101.0}]}
    ]})
}

/// acpmux `_acpmux/status`, trimmed to what the report reads (`gauges.perfSlots`).
fn daemon_status() -> Value {
    json!({"version": "x", "peers": [], "gauges": {"perfSlots": {
        "slots": {"daemon.transfer_history.pack_bytes": {"unit": "bytes", "kind": "sum", "value": 5_242_880},
                  "daemon.log.lines": {"unit": "lines", "kind": "count", "value": 1200},
                  "daemon.app_sockets.open_max": {"unit": "sockets", "kind": "max", "value": 4}},
        "threads": [{"name": "tokio-runtime-worker", "cpu_ms": 9000, "threads": 8},
                    {"name": "transfer-pack", "cpu_ms": 12000, "threads": 1}]}}})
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
        daemon: Some(Ok(daemon_status())),
        window: None,
    }
}

#[test]
fn window_is_embedded_and_named_in_sources_only_when_asked() {
    let plain = report::build(&inputs());
    assert!(plain.get("window").is_none());
    assert!(plain["sources"].get("perf_doctor.window").is_none());
    assert!(report::table(&plain).contains("cmux doctor --window"));

    let mut measured = inputs();
    measured.window = Some(Ok(json!({"seconds": 10, "processes": {"rows": []}})));
    let built = report::build(&measured);
    assert_eq!(built["window"]["seconds"], 10);
    assert_eq!(built["sources"]["perf_doctor.window"], "ok");
    assert!(report::table(&built).contains("Measured window"));

    let mut failed = inputs();
    failed.window = Some(Err("timed out".into()));
    let built = report::build(&failed);
    assert!(built.get("window").is_none());
    assert_eq!(built["sources"]["perf_doctor.window"], "error: timed out");
}

#[test]
fn parses_flags() {
    assert_eq!(
        parse(&words("")).unwrap(),
        Some(Command { json: false, bundle: None, window: None })
    );
    assert_eq!(
        parse(&words("--json")).unwrap(),
        Some(Command { json: true, bundle: None, window: None })
    );
    assert_eq!(
        parse(&words("--bundle")).unwrap(),
        Some(Command { json: false, bundle: Some(None), window: None })
    );
    assert_eq!(
        parse(&words("--bundle out.json --json")).unwrap(),
        Some(Command { json: true, bundle: Some(Some("out.json".into())), window: None })
    );
    assert_eq!(
        parse(&words("--window")).unwrap(),
        Some(Command { json: false, bundle: None, window: Some(10) })
    );
    assert_eq!(
        parse(&words("--window 30 --json")).unwrap(),
        Some(Command { json: true, bundle: None, window: Some(30) })
    );
    assert!(parse(&words("--window 0")).is_err());
    assert!(parse(&words("--window 121")).is_err());
    assert_eq!(parse(&words("--help")).unwrap(), None);
    assert!(parse(&words("--nope")).is_err());
    assert_eq!(
        parse(&words("--bundle -")).unwrap(),
        Some(Command { json: false, bundle: Some(Some("-".into())), window: None })
    );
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
fn frames_by_source() {
    let built = report::build(&inputs());
    let frames = built["frames"].as_array().unwrap();
    assert_eq!(frames[0]["source"], "main thread");
    assert_eq!(frames[0]["over_16_7ms"], 8);
    assert_eq!(frames[0]["over_8_3ms"], 40);
    assert_eq!(frames[0]["max_ms"], 75.0);
    assert_eq!(frames[1]["source"], "visible chat");
    assert_eq!(frames[1]["over_16_7ms"], 12);
}

/// CPU and RAM by process come from the app's own counters (no process scan).
#[test]
fn processes_by_cpu_from_the_newest_window() {
    let built = report::build(&inputs());
    let processes = built["processes"].as_array().unwrap();
    assert_eq!(processes[0]["pid"], 100);
    assert_eq!(processes[0]["kind"], "app");
    assert_eq!(processes[0]["footprint_mb"], 101.0);
    assert_eq!(processes[0]["cpu_percent"], 6.0); // 600 of 10000 ms
    assert_eq!(processes[1]["kind"], "cef-renderer");
    assert!(report::table(&built).contains("cef-renderer"));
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
    assert_eq!(APP_DOCTOR_METHOD, "app.doctor");
    let swift = include_str!(
        "../../../../../../../Packages/macOS/CmuxNext/Sources/CmuxNextControl/Diagnostics/AppDoctorControl.swift"
    );
    assert!(swift.contains("\"app.doctor\""));
}

/// The lag-source slots: the app's summed over its windows (a max is the largest), the daemon's as
/// it counts them, and the daemon's CPU by thread, largest first.
#[test]
fn daemon_and_transport_slots() {
    let built = report::build(&inputs());
    let section = &built["daemon_transport"];
    let app = section["app_slots"].as_array().unwrap();
    let find = |list: &[Value], id: &str| list.iter().find(|s| s["id"] == id).cloned().unwrap();
    assert_eq!(find(app, "app.line_transport.decode_us")["value"], 2200);
    assert_eq!(find(app, "app.line_transport.readers_max")["value"], 3);
    let daemon = section["daemon_slots"].as_array().unwrap();
    assert_eq!(find(daemon, "daemon.log.lines")["value"], 1200);
    assert_eq!(section["daemon_threads"][0]["name"], "transfer-pack");
    assert_eq!(built["sources"]["acpmux.status"], "ok");
    let table = report::table(&built);
    assert!(table.contains("Daemon and transport"), "{table}");
    assert!(table.contains("5.0 MB"), "{table}");
    assert!(table.contains("2.2 ms"), "{table}");
    assert!(table.contains("transfer-pack 12000 ms (x1)"), "{table}");
}

/// The sidebar's reply cache, from the app's slots: hash and version answers are hits.
#[test]
fn sidebar_reply_cache_from_slots() {
    let built = report::build(&inputs());
    let row =
        built["caches"].as_array().unwrap().iter().find(|c| c["name"] == "sidebar.reply").cloned();
    let row = row.unwrap();
    assert_eq!(row["hits"], 30);
    assert_eq!(row["misses"], 10);
    assert_eq!(row["hit_rate"], 0.75);
}

/// A daemon or app without perf slots (before #70585) leaves the section empty and says so.
#[test]
fn daemon_without_perf_slots() {
    let mut inputs = inputs();
    inputs.daemon = Some(Ok(json!({"gauges": {}})));
    inputs.perf = Some(Err("missing".into()));
    let built = report::build(&inputs);
    assert_eq!(built["daemon_transport"]["daemon_slots"], json!([]));
    assert_eq!(built["daemon_transport"]["app_slots"], json!([]));
    assert!(report::table(&built).contains("predates perf slots"));
    inputs.daemon = Some(Err("no answer in 4 s".into()));
    let built = report::build(&inputs);
    assert_eq!(built["sources"]["acpmux.status"], "error: no answer in 4 s");
}
