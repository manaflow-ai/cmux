//! Scale benchmark and allocation regression tests for `peer_snapshot::lru::SnapshotIndex`
//! and `ByteCounter`.

use super::super::*;
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

fn bench_store_with_n(dir: &std::path::Path, n: usize, half_due: bool) -> Store {
    let mut store = Store::new(
        dir.to_path_buf(),
        Arc::new(StdMutex::new(Dropped::default())),
        Arc::new(StdMutex::new(None)),
    );
    store.scanned = true;
    let future = Instant::now() + Duration::from_secs(3600);
    for i in 0..n {
        let k = (format!("peer-{}", i % 32), format!("sess-{i:06}"));
        let head = Head {
            peer: k.0.clone(),
            session_id: k.1.clone(),
            generation: Some(1),
            captured_at: (i as u64) + 1,
            from_start: true,
            first_seq: 1,
            last_seq: 10,
            host_last_seq: 10,
            since: 0,
            summary: json!({"sessionId": k.1, "status": "idle", "title": format!("chat {i}")}),
            turn_opener: None,
        };
        let mut c = Kept::new(head, 1);
        c.records = Some(BTreeMap::new());
        c.memory = 1;
        c.own = 1;
        c.used = (i as u64) + 1;
        if half_due && i % 2 == 1 {
            c.due = Some(future + Duration::from_millis(i as u64));
        }
        store.memory += 1;
        store.own += 1;
        store.copies.insert(k.clone(), c);
        store.sync_copy(&k);
    }
    store
}

/// Eviction (`trim_memory`, `trim_kept`) and head-size accounting (`charge`) must not perform
/// `O(N)` per-entry `Key` clones or allocate a JSON buffer per `charge`.
#[cfg(target_os = "linux")]
#[test]
fn eviction_and_charge_stay_sublinear_in_allocations() {
    use crate::hub::peer_snapshot::thread_allocations;

    let dir = cmux_unix_socket::short_test_dir("acpmux-ps-alloc");
    let mut store = bench_store_with_n(dir.path(), 1_000, false);

    // 50 single-victim memory unloads over 1,000 copies: O(log N), zero per-copy Key clones.
    let mut mem_allocs = 0usize;
    for _ in 0..50 {
        let saved = store.memory;
        store.memory = MEMORY_BYTES + 1;
        let (_, allocs) = thread_allocations(|| store.trim_memory(None));
        mem_allocs += allocs;
        store.memory = saved.saturating_sub(1);
    }
    assert!(
        mem_allocs < 500,
        "50 trim_memory unloads over 1000 copies made {mem_allocs} allocations (expected O(1)/call)"
    );

    // 200 charge() calls: ByteCounter performs zero heap allocations.
    let probe = store.copies.keys().next().unwrap().clone();
    store.own = store.copies[&probe].own;
    let (_, charge_allocs) = thread_allocations(|| {
        for _ in 0..200 {
            store.charge(&probe);
        }
    });
    assert_eq!(charge_allocs, 0, "charge() should not allocate when measuring head JSON length");
}

#[cfg(target_os = "linux")]
#[test]
#[ignore = "manual scale benchmark for peer_snapshot LRU eviction, disk_with, write_due, and charge at 1k and 11k copies"]
fn bench_peer_snapshot_eviction_and_charge_at_scale() {
    use crate::hub::peer_snapshot::{thread_allocations, thread_peak_bytes};

    let percentile = |sorted: &[u128], num: usize, den: usize| -> u128 {
        if sorted.is_empty() {
            return 0;
        }
        sorted[((sorted.len() - 1) * num) / den]
    };

    for n in [1_000usize, 11_000usize] {
        let dir = cmux_unix_socket::short_test_dir("acpmux-ps-bench");
        let mut store = bench_store_with_n(dir.path(), n, true);

        // 1) trim_memory: 200 single-victim unloads over N copies
        let mut trim_mem_us = Vec::with_capacity(200);
        let mut trim_mem_allocs = 0usize;
        let mut trim_mem_peak = 0usize;
        for _ in 0..200 {
            let saved_mem = store.memory;
            store.memory = MEMORY_BYTES + 1;
            let t = Instant::now();
            let ((_, peak), allocs) =
                thread_allocations(|| thread_peak_bytes(|| store.trim_memory(None)));
            trim_mem_us.push(t.elapsed().as_micros());
            trim_mem_allocs += allocs;
            trim_mem_peak = trim_mem_peak.max(peak);
            store.memory = saved_mem.saturating_sub(1);
        }
        trim_mem_us.sort_unstable();

        // 2) trim_kept: 200 single-victim evictions over N copies
        let keep_key = (String::from("peer-0"), String::from("sess-keep"));
        let mut trim_kept_us = Vec::with_capacity(200);
        let mut trim_kept_allocs = 0usize;
        let mut trim_kept_peak = 0usize;
        for _ in 0..200 {
            let saved_own = store.own;
            store.own = KEPT_TOTAL + 1;
            let t = Instant::now();
            let ((_, peak), allocs) =
                thread_allocations(|| thread_peak_bytes(|| store.trim_kept(&keep_key)));
            trim_kept_us.push(t.elapsed().as_micros());
            trim_kept_allocs += allocs;
            trim_kept_peak = trim_kept_peak.max(peak);
            store.own = saved_own.saturating_sub(1);
        }
        trim_kept_us.sort_unstable();

        // 3) evict_disk: 200 single-victim disk evictions over remaining N copies
        let mut evict_disk_us = Vec::with_capacity(200);
        let mut evict_disk_allocs = 0usize;
        let mut evict_disk_peak = 0usize;
        for _ in 0..200 {
            let need = TOTAL_BYTES.saturating_sub(store.disk_with(None, 0)) + 1;
            let t = Instant::now();
            let ((_, peak), allocs) =
                thread_allocations(|| thread_peak_bytes(|| store.evict_disk(None, need)));
            evict_disk_us.push(t.elapsed().as_micros());
            evict_disk_allocs += allocs;
            evict_disk_peak = evict_disk_peak.max(peak);
        }
        evict_disk_us.sort_unstable();

        // 4) write_due(None, When::Due) with future due timers (idle tick scan): 200 ticks
        let mut due_us = Vec::with_capacity(200);
        let mut due_allocs = 0usize;
        for _ in 0..200 {
            let t = Instant::now();
            let (_, allocs) = thread_allocations(|| store.write_due(None, When::Due));
            due_us.push(t.elapsed().as_micros());
            due_allocs += allocs;
        }
        due_us.sort_unstable();

        // 5) charge(): 1,000 head-size checks
        let probe_key = store.copies.keys().next().unwrap().clone();
        store.own = store.copies[&probe_key].own;
        let t = Instant::now();
        let ((_, charge_peak), charge_allocs) = thread_allocations(|| {
            thread_peak_bytes(|| {
                for _ in 0..1_000 {
                    store.charge(&probe_key);
                }
            })
        });
        let charge_us = t.elapsed().as_micros();

        println!(
            "PS_BENCH n={n} trim_memory(200): p50={}us p99={}us allocs={trim_mem_allocs} peak={trim_mem_peak}B",
            percentile(&trim_mem_us, 50, 100),
            percentile(&trim_mem_us, 99, 100),
        );
        println!(
            "PS_BENCH n={n} trim_kept(200): p50={}us p99={}us allocs={trim_kept_allocs} peak={trim_kept_peak}B",
            percentile(&trim_kept_us, 50, 100),
            percentile(&trim_kept_us, 99, 100),
        );
        println!(
            "PS_BENCH n={n} evict_disk(200): p50={}us p99={}us allocs={evict_disk_allocs} peak={evict_disk_peak}B",
            percentile(&evict_disk_us, 50, 100),
            percentile(&evict_disk_us, 99, 100),
        );
        println!(
            "PS_BENCH n={n} write_due_idle(200): p50={}us p99={}us allocs={due_allocs}",
            percentile(&due_us, 50, 100),
            percentile(&due_us, 99, 100),
        );
        println!(
            "PS_BENCH n={n} charge(1000): total={}us allocs={charge_allocs} peak={charge_peak}B",
            charge_us,
        );
    }
}
