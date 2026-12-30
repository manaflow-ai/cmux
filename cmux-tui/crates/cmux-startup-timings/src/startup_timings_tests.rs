use super::*;

#[test]
fn the_laps_after_ready_go_on_the_line_of_their_start_and_change_no_other_field() {
    let dir = std::env::temp_dir().join(format!(
        "cmux-startup-after-ready-{}-{}",
        std::process::id(),
        unix_now_ms()
    ));
    fs::create_dir_all(&dir).unwrap();
    let mut timings = StartupTimings::start();
    timings.lap("socket.bind");
    let (other, mine) = (timings.to_line(7, 100), timings.to_line(8, 200));
    append_startup_timings(&dir, &other).unwrap();
    append_startup_timings(&dir, &mine).unwrap();
    let laps = serde_json::json!([{"step":"session.restate.part","ms":1.5,"values":12}]);
    assert!(add_after_ready(&dir, 8, 200, &laps).unwrap());
    assert!(!add_after_ready(&dir, 9, 200, &laps).unwrap(), "no line of that start");
    let text = fs::read_to_string(dir.join(STARTUP_TIMINGS_FILE)).unwrap();
    let _ = fs::remove_dir_all(&dir);
    let lines = text
        .lines()
        .map(|line| serde_json::from_str::<serde_json::Value>(line).unwrap())
        .collect::<Vec<_>>();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0], other, "the line of another start does not change");
    assert_eq!(lines[1]["after_ready"], laps);
    assert_eq!(lines[1]["total_ms"], mine["total_ms"]);
    assert_eq!(lines[1]["steps"], mine["steps"]);
}

/// A count is an entry in its place between the laps, with its number and no time.
#[test]
fn a_count_of_parked_terminals_is_an_entry_with_its_number_and_no_time() {
    let mut timings = StartupTimings::start();
    timings.lap("socket.bind");
    timings.record_count("mux.build.output_store.parked_terminals", 9);
    timings.lap("server.attach");
    let names: Vec<_> = timings.steps().into_iter().map(|(step, _)| step).collect();
    assert_eq!(names, ["socket.bind", "mux.build.output_store.parked_terminals", "server.attach"]);
    assert_eq!(
        timings.to_line(7, 100)["steps"][1],
        serde_json::json!({
            "step": "mux.build.output_store.parked_terminals", "ms": 0.0, "rows": 9
        })
    );
}

#[test]
fn absorbed_laps_keep_their_order_and_name_the_untimed_rest() {
    let mut outer = StartupTimings::start();
    outer.lap("socket.bind");
    let mut inner = StartupTimings::start();
    inner.lap("registry.open");
    std::thread::sleep(Duration::from_millis(5));
    outer.absorb(inner, "open.other");
    outer.lap("server.attach");
    let names: Vec<_> = outer.steps().into_iter().map(|(step, _)| step).collect();
    assert_eq!(names, ["socket.bind", "registry.open", "open.other", "server.attach"]);
    let sum: Duration = outer.steps().iter().map(|(_, took)| *took).sum();
    assert!(sum <= outer.total());
    assert!(outer.steps()[2].1 >= Duration::from_millis(5));
}

#[test]
fn the_process_marks_are_the_first_laps() {
    process_mark("process.start");
    std::thread::sleep(Duration::from_millis(5));
    process_mark("process.args");
    let mut timings = StartupTimings::from_process_start("process.server_setup");
    timings.lap("socket.bind");
    let names: Vec<_> = timings.steps().iter().map(|(step, _)| *step).collect();
    assert_eq!(names, ["process.args", "process.server_setup", "socket.bind"]);
    assert!(timings.steps()[0].1 >= Duration::from_millis(5));
    assert!(timings.total() >= Duration::from_millis(5));
    let again = StartupTimings::from_process_start("process.server_setup");
    assert!(again.steps().is_empty(), "the marks are taken once");
}

#[test]
fn the_file_keeps_only_the_latest_starts() {
    let dir = std::env::temp_dir().join(format!(
        "cmux-startup-timings-{}-{}",
        std::process::id(),
        unix_now_ms()
    ));
    fs::create_dir_all(&dir).unwrap();
    for pid in 0..(KEPT_STARTS as u32 + 3) {
        append_startup_timings(&dir, &StartupTimings::start().to_line(pid, 1)).unwrap();
    }
    let text = fs::read_to_string(dir.join(STARTUP_TIMINGS_FILE)).unwrap();
    let _ = fs::remove_dir_all(&dir);
    let pids: Vec<u64> = text
        .lines()
        .map(|line| {
            serde_json::from_str::<serde_json::Value>(line).unwrap()["pid"].as_u64().unwrap()
        })
        .collect();
    assert_eq!(pids.len(), KEPT_STARTS);
    assert_eq!(pids.first(), Some(&3));
    assert_eq!(pids.last(), Some(&(KEPT_STARTS as u64 + 2)));
}

#[test]
fn slowest_and_summary_preserve_stable_tie_order_for_small_and_large_k() {
    let mut timings = StartupTimings::start();
    let cases = [
        ("s0", 10),
        ("s1", 50),
        ("s2", 50),
        ("s3", 20),
        ("s4", 50),
        ("s5", 30),
        ("s6", 20),
        ("s7", 40),
        ("s8", 40),
        ("s9", 5),
        ("s10", 50),
        ("s11", 10),
    ];
    for (name, ms) in cases {
        timings.record(name, Duration::from_millis(ms));
    }
    assert_eq!(timings.slowest(0), "");
    assert_eq!(timings.slowest(3), "s1 50 ms, s2 50 ms, s4 50 ms");
    assert_eq!(
        timings.slowest(10),
        "s1 50 ms, s2 50 ms, s4 50 ms, s10 50 ms, s7 40 ms, s8 40 ms, s5 30 ms, s3 20 ms, s6 20 ms, s0 10 ms"
    );
    let summary = timings.summary();
    assert!(summary.ends_with("slowest: s1 50 ms, s2 50 ms, s4 50 ms"), "{summary}");
}

#[test]
fn add_after_ready_handles_escaped_keys_duplicates_and_malformed_lines() {
    let dir = std::env::temp_dir().join(format!(
        "cmux-startup-edge-{}-{}",
        std::process::id(),
        unix_now_ms()
    ));
    fs::create_dir_all(&dir).unwrap();
    let content = concat!(
        "not valid json\n",
        r#"{"pid": 7.0, "at_ms": 100, "steps": []}"#,
        "\n",
        r#"{"pid": 7, "at_ms": 99, "pid": 8, "at_ms": 100, "steps": [{"step": "pid", "ms": 1.0}]}"#,
        "\n",
        r#"{"p\u0069d": 9, "at_ms": 200, "steps": []}"#,
        "\n",
    );
    fs::write(dir.join(STARTUP_TIMINGS_FILE), content).unwrap();
    let laps = serde_json::json!([{"step": "tail", "ms": 2.0}]);
    // Float pid 7.0 is not u64, must not match.
    assert!(!add_after_ready(&dir, 7, 100, &laps).unwrap());
    // Duplicate pid/at_ms where last key wins (pid=8, at_ms=100) must match.
    assert!(add_after_ready(&dir, 8, 100, &laps).unwrap());
    // Escaped key "p\u0069d": 9 must fall back to serde_json and match.
    assert!(add_after_ready(&dir, 9, 200, &laps).unwrap());
    let out = fs::read_to_string(dir.join(STARTUP_TIMINGS_FILE)).unwrap();
    let _ = fs::remove_dir_all(&dir);
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines.len(), 4);
    assert_eq!(lines[0], "not valid json");
    let v2: serde_json::Value = serde_json::from_str(lines[2]).unwrap();
    assert_eq!(v2["after_ready"], laps);
    let v3: serde_json::Value = serde_json::from_str(lines[3]).unwrap();
    assert_eq!(v3["after_ready"], laps);
}

#[test]
fn slowest_summary_and_after_ready_handle_empty_utf8_and_u64_boundaries() {
    let empty = StartupTimings::start();
    assert_eq!(empty.slowest(0), "");
    assert_eq!(empty.slowest(5), "");
    assert!(empty.summary().ends_with("slowest: "));

    let mut timings = StartupTimings::start();
    timings.record("café.起動", Duration::from_secs(1_000_000_000_000));
    let slowest = timings.slowest(1);
    assert_eq!(slowest, "café.起動 1000000000000000 ms");

    let dir = std::env::temp_dir().join(format!(
        "cmux-startup-bounds-{}-{}",
        std::process::id(),
        unix_now_ms()
    ));
    fs::create_dir_all(&dir).unwrap();
    let laps = serde_json::json!([{"step": "café", "ms": 1.0}]);
    // Missing file returns Ok(false).
    assert!(!add_after_ready(&dir, 1, 1, &laps).unwrap());

    let content = format!(
        "{}\n{}\n{{\"pid\": {}, \"at_ms\": {}, \"steps\": [{{\"step\": \"起動\", \"ms\": 0.5}}]}}\n",
        r#"{"pid": 1, "at_ms": 1, "bad": "unterminated\"#,
        r#"{"pid": 999999999999999999999999999, "at_ms": 1, "nested": {"a": [1, {"b": "x"}]}}"#,
        u32::MAX,
        u64::MAX,
    );
    fs::write(dir.join(STARTUP_TIMINGS_FILE), content).unwrap();
    assert!(!add_after_ready(&dir, 1, 1, &laps).unwrap());
    assert!(add_after_ready(&dir, u32::MAX, u64::MAX, &laps).unwrap());
    let out = fs::read_to_string(dir.join(STARTUP_TIMINGS_FILE)).unwrap();
    let _ = fs::remove_dir_all(&dir);
    let last: serde_json::Value = serde_json::from_str(out.lines().last().unwrap()).unwrap();
    assert_eq!(last["after_ready"], laps);
}
