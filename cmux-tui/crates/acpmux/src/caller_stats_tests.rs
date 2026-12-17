use super::*;

fn caller(client: &str, pid: u32) -> Caller {
    Caller {
        client: client.to_owned(),
        origin: "local",
        pid: Some(pid),
        session: Some("s-1".to_owned()),
        proven: true,
        host: None,
    }
}

#[test]
fn each_caller_and_method_is_counted_with_its_bytes_in_the_window() {
    let stats = CallerStats::new();
    let busy = caller("turn-states", 4242);
    let quiet = caller("cmux agent", 7);
    for _ in 0..30 {
        stats.observe_request_at(&busy, "_acpmux/sessions", 100, 50);
        stats.observe_reply_at(&busy, "_acpmux/sessions", 10_000, 50);
    }
    stats.observe_request_at(&busy, "initialize", 200, 55);
    stats.observe_request_at(&quiet, "_acpmux/status", 40, 58);
    let report = stats.report_at(59, 60, 10);
    let callers = report["callers"].as_array().unwrap();
    assert_eq!(callers.len(), 2);
    assert_eq!(callers[0]["client"], "turn-states");
    assert_eq!(callers[0]["pid"], 4242);
    assert_eq!(callers[0]["session"], "s-1");
    assert_eq!(callers[0]["requests"], 31);
    assert_eq!(callers[0]["requestBytes"], 3200);
    assert_eq!(callers[0]["replyBytes"], 300_000);
    assert_eq!(callers[0]["perMinute"], 31.0);
    assert_eq!(callers[0]["methods"][0]["method"], "_acpmux/sessions");
    assert_eq!(callers[0]["methods"][0]["requests"], 30);
    assert_eq!(callers[0]["methods"][1]["method"], "initialize");
    assert_eq!(callers[1]["client"], "cmux agent");
    let methods = report["methods"].as_array().unwrap();
    assert_eq!(methods[0]["method"], "_acpmux/sessions");
    assert_eq!(methods[0]["callers"], 1);
    assert_eq!(report["windowSecs"], 60);
}

#[test]
fn requests_older_than_the_window_are_left_out_and_buckets_are_reused() {
    let stats = CallerStats::new();
    let c = caller("old", 1);
    stats.observe_request_at(&c, "m", 1, 0);
    stats.observe_request_at(&c, "m", 1, 200);
    // 60 s before 205 holds only the second request.
    assert_eq!(stats.report_at(205, 60, 10)["callers"][0]["requests"], 1);
    // The ten-minute window holds both.
    assert_eq!(stats.report_at(205, 600, 10)["callers"][0]["requests"], 2);
    // A whole ring later the slot of 0 holds 600's count, not 0's.
    stats.observe_request_at(&c, "m", 1, 600);
    let report = stats.report_at(600, 10_000, 10);
    assert_eq!(report["windowSecs"], MAX_WINDOW_SECS);
    assert_eq!(report["callers"][0]["requests"], 2);
    // Past every bucket nothing is listed.
    assert_eq!(stats.report_at(5_000, 600, 10)["callers"].as_array().map(Vec::len), Some(0));
}

#[test]
fn past_its_cap_the_pair_seen_longest_ago_makes_room() {
    let stats = CallerStats::new();
    for i in 0..ENTRIES as u64 + 3 {
        stats.observe_request_at(&caller("c", i as u32), "m", 1, i);
    }
    let report = stats.report_at(ENTRIES as u64 + 3, 600, ENTRIES * 2);
    assert_eq!(report["entries"], ENTRIES);
    assert_eq!(report["evicted"], 3);
    let pids: Vec<u64> =
        report["callers"].as_array().unwrap().iter().filter_map(|c| c["pid"].as_u64()).collect();
    assert!(!pids.contains(&0) && !pids.contains(&2), "the oldest went first: {pids:?}");
    assert!(pids.contains(&(ENTRIES as u64 + 2)));
}

#[test]
fn top_bounds_the_rows_and_the_counts_say_how_many_there_were() {
    let stats = CallerStats::new();
    for i in 0..5u32 {
        for _ in 0..=i {
            stats.observe_request_at(&caller("c", i), &format!("m{i}"), 1, 1);
        }
    }
    let report = stats.report_at(2, 60, 2);
    assert_eq!(report["callerCount"], 5);
    assert_eq!(report["methodCount"], 5);
    assert_eq!(report["callers"][0]["pid"], 4);
    assert_eq!(report["callers"].as_array().map(Vec::len), Some(2));
    assert_eq!(report["methods"][0]["method"], "m4");
}

#[test]
fn params_pick_the_window_and_top() {
    let stats = CallerStats::new();
    stats.observe_request(&caller("c", 1), "m", 1);
    let report = stats.report(&json!({"sinceSecs": 120, "top": 1}));
    assert_eq!(report["windowSecs"], 120);
    assert_eq!(report["callers"][0]["requests"], 1);
    assert_eq!(stats.report(&json!({}))["windowSecs"], 60);
}

/// `cargo test -p acpmux --release caller_stats_hasher_bench -- --ignored --nocapture`: the entry
/// map's lookup cost per request, std `RandomState` (SipHash) against `FxHasher`, same keys.
#[test]
#[ignore = "bench"]
fn caller_stats_hasher_bench() {
    use std::hash::BuildHasher;
    use std::time::Instant;

    fn run<S: BuildHasher + Default>(callers: &[Caller], methods: &[String], n: usize) -> f64 {
        let mut map: HashMap<(Caller, String), u64, S> = HashMap::default();
        for c in callers {
            for m in methods {
                map.insert((c.clone(), m.clone()), 0);
            }
        }
        let start = Instant::now();
        let mut hit = 0u64;
        for i in 0..n {
            let key = (callers[i % callers.len()].clone(), methods[i % methods.len()].clone());
            if let Some(v) = map.get_mut(&key) {
                *v += 1;
                hit += 1;
            }
        }
        std::hint::black_box(hit);
        start.elapsed().as_nanos() as f64 / n as f64
    }
    let scale: usize = std::env::var("BENCH_SCALE").ok().and_then(|s| s.parse().ok()).unwrap_or(1);
    let callers: Vec<Caller> = (0..16).map(|i| caller(&format!("client-{i}"), i)).collect();
    let methods: Vec<String> = (0..16).map(|i| format!("_acpmux/method{i}")).collect();
    let n = 2_000_000 * scale;
    for (name, f) in [
        (
            "before_siphash",
            run::<std::collections::hash_map::RandomState>
                as fn(&[Caller], &[String], usize) -> f64,
        ),
        ("after_fxhash", run::<BuildHasherDefault<FxHasher>>),
    ] {
        let mut runs: Vec<f64> = (0..5).map(|_| f(&callers, &methods, n)).collect();
        runs.sort_by(f64::total_cmp);
        println!("{name}: p50 {:.1} ns/lookup min {:.1} max {:.1}", runs[2], runs[0], runs[4]);
    }
}

#[test]
fn handler_time_is_summed_per_method_with_its_longest_and_sorts_by_busy() {
    let stats = CallerStats::new();
    let c = caller("x", 1);
    for _ in 0..10 {
        stats.observe_request_at(&c, "cheap", 10, 50);
        stats.observe_handler_at(
            &c,
            "cheap",
            Duration::from_millis(1),
            Duration::from_millis(2),
            50,
        );
    }
    stats.observe_request_at(&c, "slow", 10, 50);
    stats.observe_handler_at(&c, "slow", Duration::from_millis(40), Duration::from_millis(90), 50);
    stats.observe_handler_at(&c, "slow", Duration::from_millis(5), Duration::from_millis(7), 50);
    let by_requests = stats.report_at(59, 60, 10);
    assert_eq!(by_requests["methods"][0]["method"], "cheap");
    assert_eq!(by_requests["methods"][0]["busyMs"], 10.0);
    let by_busy = stats.report_sorted_at(59, 60, 10, true);
    let slow = &by_busy["methods"][0];
    assert_eq!(slow["method"], "slow");
    assert_eq!(slow["busyMs"], 45.0);
    assert_eq!(slow["wallMs"], 97.0);
    assert_eq!(slow["maxMs"], 90.0);
}

#[tokio::test]
async fn polled_counts_time_inside_polls_not_waits() {
    let time = HandlerTime::default();
    polled(
        async {
            std::thread::sleep(Duration::from_millis(20));
            tokio::time::sleep(Duration::from_millis(50)).await;
        },
        &time,
    )
    .await;
    let relaxed = std::sync::atomic::Ordering::Relaxed;
    let us = time.busy_us.load(relaxed);
    assert!((20_000..45_000).contains(&us), "{us}");
    if THREAD_USAGE {
        // A sync sleep inside a poll is a block: off a CPU by the thread's own choice.
        assert!(time.blocked.load(relaxed) >= 1);
        assert!(time.cpu_us.load(relaxed) < 15_000, "{}", time.cpu_us.load(relaxed));
    }
}

#[tokio::test]
async fn report_carries_runtime_metrics() {
    let v = CallerStats::new().report(&json!({}));
    assert!(v["runtime"]["workers"].as_u64().unwrap() >= 1);
    assert!(v["runtime"]["aliveTasks"].is_u64());
    assert!(v["runtime"]["globalQueueDepth"].is_u64());
}

/// Every peer link names itself `acpmux-peer`; its declared machine keeps each peer on its own
/// row, so the busiest one is named (fs-agent-lane-28, 11-29: one row for every peer).
#[test]
fn each_peer_machine_is_its_own_caller() {
    let stats = CallerStats::new();
    let peer = |host: &str| Caller {
        client: crate::peer::CLIENT_NAME.to_owned(),
        origin: "peer",
        pid: None,
        session: None,
        proven: false,
        host: Some(host.to_owned()),
    };
    for _ in 0..40 {
        stats.observe_request_at(&peer("coord-a"), "_acpmux/info", 60, 50);
        stats.observe_reply_at(&peer("coord-a"), "_acpmux/info", 50_000, 50);
    }
    stats.observe_request_at(&peer("lane-b"), "_acpmux/info", 60, 51);
    let report = stats.report_at(59, 60, 10);
    let callers = report["callers"].as_array().unwrap();
    assert_eq!(callers.len(), 2, "{report}");
    assert_eq!(callers[0]["host"], "coord-a");
    assert_eq!(callers[0]["requests"], 40);
    assert_eq!(callers[0]["replyBytes"], 2_000_000);
    assert_eq!(callers[1]["host"], "lane-b");
    assert_eq!(callers[1]["requests"], 1);
}

#[test]
fn a_declared_peer_machine_is_kept_only_when_plain() {
    let hello = |name: Value| json!({"_meta": {"acpmux": {PEER_MACHINE_FIELD: name}}});
    assert_eq!(peer_machine(&hello(json!("fs-agent-lane-4"))).as_deref(), Some("fs-agent-lane-4"));
    assert_eq!(peer_machine(&hello(json!(""))), None);
    assert_eq!(peer_machine(&hello(json!("a b\n"))), None);
    assert_eq!(peer_machine(&hello(json!("x".repeat(65)))), None);
    assert_eq!(peer_machine(&hello(json!(7))), None);
    assert_eq!(peer_machine(&json!({})), None);
}

#[test]
fn a_handler_s_polls_split_into_cpu_and_off_cpu_with_its_blocks() {
    let stats = CallerStats::new();
    let c = caller("x", 1);
    let relaxed = std::sync::atomic::Ordering::Relaxed;
    let time = HandlerTime::default();
    time.busy_us.store(90_000, relaxed);
    time.cpu_us.store(20_000, relaxed);
    time.queued_us.store(50_000, relaxed);
    time.blocked.store(3, relaxed);
    stats.observe_request_at(&c, "_acpmux/sessions", 10, 50);
    stats.observe_time_at(&c, "_acpmux/sessions", &time, Duration::from_millis(95), 50);
    let report = stats.report_sorted_at(59, 60, 10, true);
    let row = &report["methods"][0];
    assert_eq!(row["busyMs"], 90.0);
    if THREAD_USAGE {
        assert_eq!(row["cpuMs"], 20.0);
        assert_eq!(row["runQueueMs"], 50.0);
        assert_eq!(row["sleptMs"], 20.0);
        assert_eq!(row["blockedWaits"], 3);
    } else {
        assert!(row.get("cpuMs").is_none());
    }
}

#[test]
fn polled_reads_the_thread_s_cpu_time_where_it_can() {
    let time = HandlerTime::default();
    let spin = async {
        let from = std::time::Instant::now();
        let mut x = 0u64;
        while from.elapsed() < Duration::from_millis(30) {
            x = std::hint::black_box(x.wrapping_add(1));
        }
        x
    };
    let rt = tokio::runtime::Builder::new_current_thread().build().unwrap();
    rt.block_on(polled(spin, &time));
    let relaxed = std::sync::atomic::Ordering::Relaxed;
    let busy = time.busy_us.load(relaxed);
    let cpu = time.cpu_us.load(relaxed);
    assert!(busy >= 30_000, "busy {busy}");
    if THREAD_USAGE {
        // A spin is on a CPU nearly all its poll; the kernel's tick may round a few ms off.
        assert!(cpu > 0 && cpu <= busy + 10_000, "cpu {cpu} of busy {busy}");
    } else {
        assert_eq!(cpu, 0);
    }
}

#[test]
fn schedstat_reads_cpu_and_run_queue_wait_in_microseconds() {
    assert_eq!(parse_schedstat("2500000 7000000 12\n"), Some((2500, 7000)));
    assert_eq!(parse_schedstat(""), None);
    assert_eq!(parse_schedstat("x 1 2"), None);
}
