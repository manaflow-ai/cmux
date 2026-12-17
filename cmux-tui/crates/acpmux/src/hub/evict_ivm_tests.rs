//! Differential oracle (10,000 ops) and same-harness N=1,000 / N=11,000 benchmarks for
//! [`super::index::EvictedIndex`].

use super::super::{LOCAL_HOST_ID, SessionReceipt, SessionStatus};
use super::index::EvictedIndex;
use super::{Evicted, EvictedKeys};
use std::cmp::Reverse;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Arc;

struct Rng(u64);

impl Rng {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn usize(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }

    fn chance(&mut self, num: u64, den: u64) -> bool {
        (self.next_u64() % den) < num
    }
}

fn naive_live_len(map: &HashMap<String, Arc<Evicted>>) -> usize {
    map.values().filter(|row| row.keys.status != SessionStatus::Closed).count()
}

fn naive_open_rows_from(
    map: &HashMap<String, Arc<Evicted>>,
    from: Option<u64>,
    most: usize,
) -> Vec<String> {
    let mut rows: Vec<(Reverse<u64>, String)> = map
        .values()
        .filter(|row| row.keys.status != SessionStatus::Closed)
        .filter(|row| from.is_none_or(|at| row.keys.updated_at <= at))
        .map(|row| (Reverse(row.keys.updated_at), row.keys.id.clone()))
        .collect();
    rows.sort();
    rows.truncate(most);
    rows.into_iter().map(|(_, id)| id).collect()
}

fn naive_ids_matching_named(map: &HashMap<String, Arc<Evicted>>, key: &str) -> Vec<String> {
    if key.is_empty() {
        return Vec::new();
    }
    let qualified = SessionReceipt::split_qualified_id(key)
        .filter(|(host, _)| *host == LOCAL_HOST_ID)
        .map(|(_, id)| id);
    let bare = !key.contains('/');
    let ids: BTreeSet<String> = map
        .values()
        .filter(|row| {
            let m = &row.keys;
            let alias = m.alias.as_deref();
            qualified == Some(m.id.as_str())
                || m.id.starts_with(key)
                || m.name.starts_with(key)
                || alias.is_some_and(|a| a.starts_with(key))
                || m.handle.as_deref().is_some_and(|h| h.starts_with(key))
                || m.former_names.iter().any(|n| n.starts_with(key))
                || (bare && crate::session_name::ends_with_segments(&m.name, key))
        })
        .map(|row| row.keys.id.clone())
        .collect();
    ids.into_iter().collect()
}

fn naive_ids_for_create(
    map: &HashMap<String, Arc<Evicted>>,
    id: &str,
    create_key: Option<&str>,
    name: Option<&str>,
    agent_session_id: Option<&str>,
) -> Vec<String> {
    let ids: BTreeSet<String> = map
        .values()
        .filter(|row| {
            let m = &row.keys;
            m.id == id
                || (create_key.is_some() && m.create_key.as_deref() == create_key)
                || name.is_some_and(|n| m.name == n)
                || agent_session_id.is_some_and(|a| m.agent_session_id.as_deref() == Some(a))
        })
        .map(|row| row.keys.id.clone())
        .collect();
    ids.into_iter().collect()
}

fn naive_ids_by_create_key(map: &HashMap<String, Arc<Evicted>>, key: &str) -> Vec<String> {
    let ids: BTreeSet<String> = map
        .values()
        .filter(|row| row.keys.create_key.as_deref() == Some(key))
        .map(|row| row.keys.id.clone())
        .collect();
    ids.into_iter().collect()
}

fn naive_first_free_agent_name(
    map: &HashMap<String, Arc<Evicted>>,
    resident: &HashSet<String>,
    agent: &str,
) -> String {
    let mut taken: Vec<String> = resident.iter().cloned().collect();
    taken.extend(map.values().map(|r| r.keys.name.clone()));
    for n in 0usize.. {
        let candidate = if n == 0 { agent.to_owned() } else { format!("{agent}-{n}") };
        if !taken.contains(&candidate) {
            return candidate;
        }
    }
    unreachable!()
}

fn naive_first_free_suffixed_name(
    map: &HashMap<String, Arc<Evicted>>,
    resident: &HashSet<String>,
    name: &str,
) -> String {
    let mut taken: Vec<String> = resident.iter().cloned().collect();
    taken.extend(map.values().map(|r| r.keys.name.clone()));
    crate::hub::new_request::suffixed_name(&taken, name)
}

fn make_random_keys(rng: &mut Rng, id_num: usize) -> EvictedKeys {
    let id = format!("sess-{id_num:04}");
    let status = match rng.usize(10) {
        0 => SessionStatus::Idle,
        1 => SessionStatus::Ready,
        2 => SessionStatus::Running,
        _ => SessionStatus::Closed,
    };
    let name = match rng.usize(7) {
        0 => format!("coord-{}/lane-{}", rng.usize(8), rng.usize(30)),
        1 => format!("a/b/leaf-{}", rng.usize(25)),
        2 => format!("claude-{}", rng.usize(20)),
        3 => format!("/leading-{}", rng.usize(10)),
        4 => format!("trailing-{}/", rng.usize(10)),
        5 => format!("café-{}", rng.usize(15)),
        _ => format!("work-{}", rng.usize(40)),
    };
    let alias = rng.chance(1, 3).then(|| format!("alias-{}", rng.usize(25)));
    let handle = rng.chance(1, 3).then(|| format!("h{:03x}", rng.usize(30)));
    let former_count = rng.usize(4);
    let former_names = (0..former_count).map(|_| format!("old-{}", rng.usize(30))).collect();
    let create_key = rng.chance(1, 3).then(|| format!("ck-{}", rng.usize(25)));
    let agent_session_id = rng.chance(1, 3).then(|| format!("asid-{}", rng.usize(25)));
    EvictedKeys {
        id,
        name,
        status,
        updated_at: 1_000 + (rng.next_u64() % 200),
        alias,
        handle,
        former_names,
        create_key,
        agent_session_id,
        has_draft: rng.chance(1, 5),
    }
}

#[test]
fn evicted_index_10k_op_differential_oracle() {
    let mut rng = Rng(0xdead_beef_cafe_1234);
    let mut index = EvictedIndex::default();
    let mut oracle: HashMap<String, Arc<Evicted>> = HashMap::new();
    let resident: HashSet<String> =
        ["claude", "claude-1", "work-0", "work-0-2"].into_iter().map(str::to_owned).collect();

    let probe_keys = [
        "",
        "sess-00",
        "sess-0012",
        "local/sess-0012",
        "remote/sess-0012",
        "coord-1",
        "coord-1/lane-3",
        "lane-3",
        "leaf-5",
        "leading-2",
        "trailing-1",
        "café-",
        "alias-4",
        "h00a",
        "old-7",
        "work-",
        "nonexistent-xyz",
    ];

    for step in 0..10_000usize {
        let op = rng.usize(100);
        if op < 55 {
            // Insert or overwrite (including status flip, timestamp change, rename).
            let id_num = rng.usize(180);
            let keys = make_random_keys(&mut rng, id_num);
            let id = keys.id.clone();
            let row = Arc::new(Evicted::from_keys_for_test(keys));
            index.insert(id.clone(), row.clone());
            oracle.insert(id, row);
        } else if op < 65 && !oracle.is_empty() {
            // In-place payload update with unchanged keys (`set_evicted_usage`).
            let id_num = rng.usize(180);
            let id = format!("sess-{id_num:04}");
            if let Some(existing) = oracle.get(&id).cloned() {
                let updated = Arc::new(Evicted::from_keys_for_test(existing.keys.clone()));
                index.replace_same_keys(&id, updated.clone());
                oracle.insert(id, updated);
            }
        } else if op < 95 {
            // Single remove.
            let id_num = rng.usize(180);
            let id = format!("sess-{id_num:04}");
            let a = index.remove(&id).is_some();
            let b = oracle.remove(&id).is_some();
            assert_eq!(a, b, "step {step} remove presence mismatch for {id}");
        } else {
            // Bulk delete burst (~10-25 keys).
            let burst = 10 + rng.usize(16);
            for _ in 0..burst {
                let id = format!("sess-{:04}", rng.usize(180));
                assert_eq!(index.remove(&id).is_some(), oracle.remove(&id).is_some());
            }
        }

        // Verify bit-for-bit equivalence after EVERY SINGLE STEP.
        assert_eq!(index.len(), oracle.len(), "step {step}: len mismatch");
        assert_eq!(index.live_len(), naive_live_len(&oracle), "step {step}: live_len mismatch");

        let from = rng.chance(1, 2).then(|| 1_000 + (rng.next_u64() % 200));
        let most = match rng.usize(5) {
            0 => 0,
            1 => 1,
            2 => 5,
            3 => 20,
            _ => 200,
        };
        let actual_open: Vec<String> =
            index.open_rows_from(from, most).into_iter().map(|r| r.keys.id.clone()).collect();
        let expected_open = naive_open_rows_from(&oracle, from, most);
        assert_eq!(
            actual_open, expected_open,
            "step {step}: open_rows_from({from:?}, {most}) mismatch"
        );

        let key = probe_keys[rng.usize(probe_keys.len())];
        let qualified = SessionReceipt::split_qualified_id(key)
            .filter(|(host, _)| *host == LOCAL_HOST_ID)
            .map(|(_, id)| id);
        assert_eq!(
            index.ids_matching_named(key, qualified),
            naive_ids_matching_named(&oracle, key),
            "step {step}: ids_matching_named({key:?}) mismatch"
        );

        let cid = format!("sess-{:04}", rng.usize(180));
        let ck = rng.chance(1, 2).then(|| format!("ck-{}", rng.usize(25)));
        let cname = rng.chance(1, 2).then(|| format!("work-{}", rng.usize(40)));
        let asid = rng.chance(1, 2).then(|| format!("asid-{}", rng.usize(25)));
        assert_eq!(
            index.ids_for_create(&cid, ck.as_deref(), cname.as_deref(), asid.as_deref()),
            naive_ids_for_create(&oracle, &cid, ck.as_deref(), cname.as_deref(), asid.as_deref()),
            "step {step}: ids_for_create mismatch"
        );
        if let Some(ref ck_val) = ck {
            assert_eq!(
                index.ids_by_create_key(ck_val),
                naive_ids_by_create_key(&oracle, ck_val),
                "step {step}: ids_by_create_key({ck_val:?}) mismatch"
            );
        }
        if let Some(ref n_val) = cname {
            assert_eq!(
                index.has_name(n_val),
                oracle.values().any(|r| r.keys.name == *n_val),
                "step {step}: has_name({n_val:?}) mismatch"
            );
        }

        if step % 100 == 0 {
            assert_eq!(
                index.first_free_agent_name(&resident, "claude"),
                naive_first_free_agent_name(&oracle, &resident, "claude"),
                "step {step}: first_free_agent_name mismatch"
            );
            assert_eq!(
                index.first_free_suffixed_name(&resident, "work-0"),
                naive_first_free_suffixed_name(&oracle, &resident, "work-0"),
                "step {step}: first_free_suffixed_name mismatch"
            );
            let all_open: Vec<String> =
                index.open_rows().into_iter().map(|r| r.keys.id.clone()).collect();
            assert_eq!(
                all_open,
                naive_open_rows_from(&oracle, None, usize::MAX),
                "step {step}: open_rows mismatch"
            );
        }
    }

    // Drain every remaining entry and prove zero leaked entries across all 9 materialized views.
    let remaining: Vec<String> = oracle.keys().cloned().collect();
    for id in remaining {
        assert!(index.remove(&id).is_some());
        oracle.remove(&id);
    }
    assert_eq!(index.view_lengths(), [0; 10], "all views must be empty after full drain");
}

/// Same-harness before -> after benchmark at N=1,000 and N=11,000 evicted chats.
/// Run with: `cargo test --manifest-path cmux-tui/Cargo.toml -p acpmux --release --lib evicted_index_same_harness_bench -- --ignored --nocapture`
#[test]
#[ignore]
fn evicted_index_same_harness_bench() {
    use std::time::Instant;

    fn seed(n: usize) -> (EvictedIndex, HashMap<String, Arc<Evicted>>) {
        let mut index = EvictedIndex::default();
        let mut naive = HashMap::with_capacity(n);
        for i in 0..n {
            // Realistic god-daemon mix: ~98% closed evicted, ~2% idle evicted.
            let status = if i % 50 == 0 { SessionStatus::Idle } else { SessionStatus::Closed };
            let keys = EvictedKeys {
                id: format!("0190b000-0000-7000-8000-{i:012x}"),
                name: if i % 4 == 0 {
                    format!("coord-{}/lane-{i}", i % 16)
                } else {
                    format!("claude-{i}")
                },
                status,
                updated_at: 1_700_000_000_000 + ((i as u64 * 7919) % n as u64) * 10,
                alias: (i % 5 == 0).then(|| format!("alias-{i}")),
                handle: (i % 3 == 0).then(|| format!("h{i:05x}")),
                former_names: if i % 7 == 0 { vec![format!("prev-{i}")] } else { Vec::new() },
                create_key: (i % 4 == 0).then(|| format!("ck-{i}")),
                agent_session_id: (i % 2 == 0).then(|| format!("asid-{i}")),
                has_draft: false,
            };
            let id = keys.id.clone();
            let row = Arc::new(Evicted::from_keys_for_test(keys));
            index.insert(id.clone(), row.clone());
            naive.insert(id, row);
        }
        (index, naive)
    }

    fn median_us(samples: &mut [f64]) -> f64 {
        samples.sort_by(|a, b| a.total_cmp(b));
        samples[samples.len() / 2]
    }

    let resident: HashSet<String> =
        ["claude", "claude-0", "claude-1"].into_iter().map(str::to_owned).collect();

    for n in [1_000usize, 11_000usize] {
        let (mut index, mut naive) = seed(n);
        let rounds = if n == 11_000 { 40 } else { 100 };
        println!("\n=== EvictedIndex N={n} ===");

        // 1. live_len()
        let (mut b, mut a) = (Vec::with_capacity(rounds), Vec::with_capacity(rounds));
        for _ in 0..rounds {
            let t0 = Instant::now();
            std::hint::black_box(naive_live_len(&naive));
            b.push(t0.elapsed().as_secs_f64() * 1e6);
            let t1 = Instant::now();
            std::hint::black_box(index.live_len());
            a.push(t1.elapsed().as_secs_f64() * 1e6);
        }
        let (bp, ap) = (median_us(&mut b), median_us(&mut a));
        println!(
            "live_len             before p50={bp:8.2}us -> after p50={ap:8.2}us  speedup={:.1}x",
            bp / ap.max(0.001)
        );

        // 2. open_rows_from(None, 50)
        let (mut b, mut a) = (Vec::with_capacity(rounds), Vec::with_capacity(rounds));
        for _ in 0..rounds {
            let t0 = Instant::now();
            std::hint::black_box(naive_open_rows_from(&naive, None, 50));
            b.push(t0.elapsed().as_secs_f64() * 1e6);
            let t1 = Instant::now();
            std::hint::black_box(index.open_rows_from(None, 50));
            a.push(t1.elapsed().as_secs_f64() * 1e6);
        }
        let (bp, ap) = (median_us(&mut b), median_us(&mut a));
        println!(
            "open_rows_from(50)   before p50={bp:8.2}us -> after p50={ap:8.2}us  speedup={:.1}x",
            bp / ap.max(0.001)
        );

        // 3. ids_matching_named("lane-777") (bare trailing segment + prefix scans)
        let probe = format!("lane-{}", (n / 2) & !3);
        let (mut b, mut a) = (Vec::with_capacity(rounds), Vec::with_capacity(rounds));
        for _ in 0..rounds {
            let t0 = Instant::now();
            std::hint::black_box(naive_ids_matching_named(&naive, &probe));
            b.push(t0.elapsed().as_secs_f64() * 1e6);
            let t1 = Instant::now();
            std::hint::black_box(index.ids_matching_named(&probe, None));
            a.push(t1.elapsed().as_secs_f64() * 1e6);
        }
        let (bp, ap) = (median_us(&mut b), median_us(&mut a));
        println!(
            "ids_matching_named   before p50={bp:8.2}us -> after p50={ap:8.2}us  speedup={:.1}x",
            bp / ap.max(0.001)
        );

        // 4. ids_for_create (session/new collision check)
        let ck = format!("ck-{}", (n / 2) & !3);
        let cname = format!("claude-{}", n / 2 + 1);
        let asid = format!("asid-{}", (n / 2) & !1);
        let (mut b, mut a) = (Vec::with_capacity(rounds), Vec::with_capacity(rounds));
        for _ in 0..rounds {
            let t0 = Instant::now();
            std::hint::black_box(naive_ids_for_create(
                &naive,
                "new-id",
                Some(&ck),
                Some(&cname),
                Some(&asid),
            ));
            b.push(t0.elapsed().as_secs_f64() * 1e6);
            let t1 = Instant::now();
            std::hint::black_box(index.ids_for_create(
                "new-id",
                Some(&ck),
                Some(&cname),
                Some(&asid),
            ));
            a.push(t1.elapsed().as_secs_f64() * 1e6);
        }
        let (bp, ap) = (median_us(&mut b), median_us(&mut a));
        println!(
            "ids_for_create       before p50={bp:8.2}us -> after p50={ap:8.2}us  speedup={:.1}x",
            bp / ap.max(0.001)
        );

        // 5. first_free_agent_name (session/new default name allocation)
        let (mut b, mut a) = (Vec::with_capacity(rounds), Vec::with_capacity(rounds));
        for _ in 0..rounds {
            let t0 = Instant::now();
            std::hint::black_box(naive_first_free_agent_name(&naive, &resident, "claude"));
            b.push(t0.elapsed().as_secs_f64() * 1e6);
            let t1 = Instant::now();
            std::hint::black_box(index.first_free_agent_name(&resident, "claude"));
            a.push(t1.elapsed().as_secs_f64() * 1e6);
        }
        let (bp, ap) = (median_us(&mut b), median_us(&mut a));
        println!(
            "first_free_name      before p50={bp:8.2}us -> after p50={ap:8.2}us  speedup={:.1}x",
            bp / ap.max(0.001)
        );

        // 6. Single-row insert + remove cost (evict / rehydrate write overhead)
        let write_keys = EvictedKeys {
            id: "0190b000-0000-7000-8000-ffffffffffff".into(),
            name: "coord-0/lane-new".into(),
            status: SessionStatus::Idle,
            updated_at: 1_700_999_999_999,
            alias: Some("alias-new".into()),
            handle: Some("hfffff".into()),
            former_names: vec!["prev-new".into()],
            create_key: Some("ck-new".into()),
            agent_session_id: Some("asid-new".into()),
            has_draft: false,
        };
        let write_row = Arc::new(Evicted::from_keys_for_test(write_keys));
        let (mut b, mut a) = (Vec::with_capacity(rounds), Vec::with_capacity(rounds));
        for _ in 0..rounds {
            let t0 = Instant::now();
            naive.insert(write_row.keys.id.clone(), write_row.clone());
            naive.remove(&write_row.keys.id);
            b.push(t0.elapsed().as_secs_f64() * 1e6);
            let t1 = Instant::now();
            index.insert(write_row.keys.id.clone(), write_row.clone());
            index.remove(&write_row.keys.id);
            a.push(t1.elapsed().as_secs_f64() * 1e6);
        }
        let (bp, ap) = (median_us(&mut b), median_us(&mut a));
        println!("single_evict+rehyd   before p50={bp:8.2}us -> after p50={ap:8.2}us");

        // 7. Adversarial worst-case 50% bulk churn (evict half + live_len/page/resolve + rehydrate half)
        let half = n / 2;
        let bulk_rows: Vec<(String, Arc<Evicted>)> = (0..half)
            .map(|i| {
                let keys = EvictedKeys {
                    id: format!("bulk-{i:06}"),
                    name: format!("bulk-coord/lane-{i}"),
                    status: if i % 20 == 0 { SessionStatus::Idle } else { SessionStatus::Closed },
                    updated_at: 1_700_500_000_000 + i as u64,
                    alias: None,
                    handle: None,
                    former_names: Vec::new(),
                    create_key: Some(format!("bck-{i}")),
                    agent_session_id: None,
                    has_draft: false,
                };
                let id = keys.id.clone();
                (id, Arc::new(Evicted::from_keys_for_test(keys)))
            })
            .collect();
        let t0 = Instant::now();
        for (id, row) in &bulk_rows {
            naive.insert(id.clone(), row.clone());
        }
        std::hint::black_box(naive_open_rows_from(&naive, None, 50));
        std::hint::black_box(naive_ids_matching_named(&naive, "lane-10"));
        for (id, _) in &bulk_rows {
            naive.remove(id);
        }
        let naive_bulk_ms = t0.elapsed().as_secs_f64() * 1e3;

        let t1 = Instant::now();
        for (id, row) in &bulk_rows {
            index.insert(id.clone(), row.clone());
        }
        std::hint::black_box(index.open_rows_from(None, 50));
        std::hint::black_box(index.ids_matching_named("lane-10", None));
        for (id, _) in &bulk_rows {
            index.remove(id);
        }
        let ivm_bulk_ms = t1.elapsed().as_secs_f64() * 1e3;
        println!(
            "bulk_50pct_churn     before={naive_bulk_ms:8.2}ms -> after={ivm_bulk_ms:8.2}ms (per-row write+delete overhead={:.2}us)",
            ((ivm_bulk_ms - naive_bulk_ms).max(0.0) * 1000.0) / (half as f64)
        );
    }
}
