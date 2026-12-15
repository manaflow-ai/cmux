use super::*;

#[test]
fn slots_add_saturate_and_keep_their_max() {
    let count = Slot::new("t.count", "count", Kind::Count);
    count.add(2);
    count.add(3);
    assert_eq!(count.get(), 5);
    count.add(u64::MAX);
    assert_eq!(count.get(), u64::MAX, "saturates instead of wrapping");

    let max = Slot::new("t.max", "sockets", Kind::Max);
    max.max(4);
    max.max(2);
    assert_eq!(max.get(), 4);
}

#[test]
fn slots_json_names_unit_kind_and_value() {
    let bytes = Slot::new("t.bytes", "bytes", Kind::Sum);
    bytes.add(10);
    let json = slots_json(&[&bytes]);
    assert_eq!(json["t.bytes"], serde_json::json!({"unit": "bytes", "kind": "sum", "value": 10}));
}

#[test]
fn every_daemon_slot_id_is_unique_and_namespaced() {
    let mut ids: Vec<_> = slot::ALL.iter().map(|s| s.id).collect();
    assert!(ids.iter().all(|id| id.starts_with("daemon.")), "{ids:?}");
    ids.sort_unstable();
    let before = ids.len();
    ids.dedup();
    assert_eq!(ids.len(), before, "duplicate slot id");
}

#[test]
fn threads_sum_by_name_largest_first() {
    let rows = by_name(vec![
        ThreadCpu { name: "tokio-runtime-worker".into(), cpu_ns: 3 },
        ThreadCpu { name: "acpmux-pack-grow".into(), cpu_ns: 10 },
        ThreadCpu { name: "tokio-runtime-worker".into(), cpu_ns: 4 },
    ]);
    assert_eq!(
        rows,
        vec![("acpmux-pack-grow".into(), 10, 1), ("tokio-runtime-worker".into(), 7, 2)]
    );
}

#[test]
fn linux_stat_reads_utime_and_stime_past_a_comm_with_spaces() {
    let stat = "42 (acpmux pack) S 1 1 1 0 -1 4194560 100 0 0 0 7 5 0 0 20 0 1 0 100 0 0";
    assert_eq!(linux_stat_cpu_ticks(stat), Some(12));
}

#[test]
fn this_process_reads_its_named_threads() {
    let named = std::thread::Builder::new()
        .name("perf-slots-test".into())
        .spawn(|| {
            let start = std::time::Instant::now();
            while start.elapsed() < std::time::Duration::from_millis(30) {
                std::hint::spin_loop();
            }
            threads()
        })
        .expect("spawn")
        .join()
        .expect("join");
    if cfg!(any(target_os = "linux", target_os = "macos")) {
        assert!(named.iter().any(|t| t.name == "perf-slots-test"), "{named:?}");
    }
    let status = status();
    assert!(status["slots"]["daemon.transfer_history.pack_ms"]["unit"] == "ms", "{status}");
}
