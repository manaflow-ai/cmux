//! Deterministic microbenchmark for `cmux-mobile-workspaces-list` hot paths:
//! plan diffing (`diff::structure`), natural sorting (`order::natural_cmp`),
//! frame mailbox hand-off (`Frames::prepare_with` / `Frames::take`),
//! incremental `WorkspacesList` ingest + plan + frame cycles, and cold disk open.

use std::hint::black_box;
use std::sync::Arc;
use std::time::Instant;

use cmux_mobile_workspaces_list::diff::{self, IndexPath, StructureChange};
use cmux_mobile_workspaces_list::frames::{Frames, Indexed};
use cmux_mobile_workspaces_list::order;
use cmux_mobile_workspaces_list::plan::{
    Plan, PlanRow, PlanSection, RowKey, RowKind, SectionKey, SectionKind,
};
use cmux_mobile_workspaces_list::store::{MacInfo, MacState, WorkspacesList};
use cmux_mobile_workspaces_list::value::RowInput;

const RUNS: usize = 7;

fn fnv1a_u64(mut h: u64, v: u64) -> u64 {
    for b in v.to_le_bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h
}

fn fnv1a_path(h: u64, p: IndexPath) -> u64 {
    fnv1a_u64(fnv1a_u64(h, u64::from(p.section)), u64::from(p.item))
}

fn hash_change(mut h: u64, c: &StructureChange) -> u64 {
    h = fnv1a_u64(h, c.deleted_sections.len() as u64);
    for &s in &c.deleted_sections {
        h = fnv1a_u64(h, u64::from(s));
    }
    h = fnv1a_u64(h, c.inserted_sections.len() as u64);
    for &s in &c.inserted_sections {
        h = fnv1a_u64(h, u64::from(s));
    }
    h = fnv1a_u64(h, c.moved_sections.len() as u64);
    for &(o, n) in &c.moved_sections {
        h = fnv1a_u64(fnv1a_u64(h, u64::from(o)), u64::from(n));
    }
    h = fnv1a_u64(h, c.deleted_items.len() as u64);
    for &p in &c.deleted_items {
        h = fnv1a_path(h, p);
    }
    h = fnv1a_u64(h, c.inserted_items.len() as u64);
    for &p in &c.inserted_items {
        h = fnv1a_path(h, p);
    }
    h = fnv1a_u64(h, c.moved_items.len() as u64);
    for &(from, to) in &c.moved_items {
        h = fnv1a_path(fnv1a_path(h, from), to);
    }
    h
}

fn make_row(key: u64, mac: &Arc<str>, depth: u8) -> PlanRow {
    PlanRow {
        key: RowKey(key),
        id: Arc::from(format!("w\u{1f}{mac}\u{1f}ws-{key}")),
        kind: RowKind::Workspace { mac: mac.clone(), workspace: Arc::from(format!("ws-{key}")) },
        depth,
    }
}

fn make_plan(version: u64, needs: &[u64], pinned: &[u64], workspaces: &[u64]) -> Plan {
    let mac: Arc<str> = Arc::from("mac-1");
    let mut sections = Vec::with_capacity(3);
    if !needs.is_empty() {
        sections.push(PlanSection {
            key: SectionKey(1),
            id: Arc::from("needs"),
            kind: SectionKind::NeedsYou,
            rows: needs.iter().map(|&k| make_row(k, &mac, 0)).collect(),
        });
    }
    if !pinned.is_empty() {
        sections.push(PlanSection {
            key: SectionKey(2),
            id: Arc::from("pinned"),
            kind: SectionKind::Pinned,
            rows: pinned.iter().map(|&k| make_row(k, &mac, 0)).collect(),
        });
    }
    if !workspaces.is_empty() {
        sections.push(PlanSection {
            key: SectionKey(3),
            id: Arc::from("workspaces"),
            kind: SectionKind::Workspaces,
            rows: workspaces.iter().map(|&k| make_row(k, &mac, 0)).collect(),
        });
    }
    Plan { version, sections }
}

fn run_bench(name: &str, mut f: impl FnMut() -> u64) {
    let expected = f();
    let mut times_us = Vec::with_capacity(RUNS);
    for _ in 0..RUNS {
        let t0 = Instant::now();
        let h = black_box(f());
        let dt = t0.elapsed().as_secs_f64() * 1e6;
        assert_eq!(h, expected, "checksum mismatch in {name}");
        times_us.push(dt);
    }
    times_us.sort_by(f64::total_cmp);
    let min = times_us.first().copied().unwrap_or(0.0);
    let median = times_us.get(RUNS / 2).copied().unwrap_or(0.0);
    println!("{name:<36} min={min:10.1} us  median={median:10.1} us  checksum={expected:016x}");
}

fn bench_diff_identical_1000() {
    let needs: Vec<u64> = (10..30).collect();
    let pinned: Vec<u64> = (30..80).collect();
    let ws: Vec<u64> = (80..1010).collect();
    let plan = make_plan(1, &needs, &pinned, &ws);
    run_bench("diff_structure_identical_1000", || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..200 {
            let c = diff::structure(black_box(&plan), black_box(&plan));
            h = hash_change(h, &c);
        }
        h
    });
}

fn bench_diff_steady_1000() {
    let needs_a: Vec<u64> = (10..30).collect();
    let pinned_a: Vec<u64> = (30..80).collect();
    let ws_a: Vec<u64> = (80..1010).collect();
    let old = make_plan(1, &needs_a, &pinned_a, &ws_a);

    let mut needs_b = needs_a.clone();
    needs_b.push(500);
    let mut ws_b: Vec<u64> = ws_a.iter().copied().filter(|&k| k != 500 && k != 750).collect();
    ws_b.insert(12, 750);
    let new = make_plan(2, &needs_b, &pinned_a, &ws_b);

    run_bench("diff_structure_steady_1000", || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..100 {
            let c = diff::structure(black_box(&old), black_box(&new));
            h = hash_change(h, &c);
        }
        h
    });
}

fn bench_diff_reorder_1000() {
    let needs_a: Vec<u64> = (10..30).collect();
    let pinned_a: Vec<u64> = (30..80).collect();
    let ws_a: Vec<u64> = (80..1010).collect();
    let old = make_plan(1, &needs_a, &pinned_a, &ws_a);

    let mut needs_b: Vec<u64> = (15..30).collect();
    needs_b.extend(200..210);
    let mut pinned_b = pinned_a.clone();
    pinned_b.reverse();
    let mut ws_b: Vec<u64> = ws_a
        .iter()
        .copied()
        .filter(|&k| !(200..210).contains(&k) && !(900..920).contains(&k))
        .collect();
    // Relocate 60 rows deterministically.
    for i in 0..60 {
        let from = (i * 13) % ws_b.len();
        let val = ws_b.remove(from);
        let to = (i * 29 + 7) % (ws_b.len() + 1);
        ws_b.insert(to, val);
    }
    ws_b.extend(1100..1120);
    let new = make_plan(2, &needs_b, &pinned_b, &ws_b);

    run_bench("diff_structure_reorder_1000", || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..50 {
            let c = diff::structure(black_box(&old), black_box(&new));
            h = hash_change(h, &c);
        }
        h
    });
}

fn bench_order_natural_cmp_sort_500() {
    let mut base: Vec<String> = Vec::with_capacity(500);
    let prefixes = [
        "worker-",
        "PR #",
        "Lane ",
        "agent_0",
        "Build-",
        "MacBook Pro ",
        "feature/wave-",
        "Sprint ",
        "task-",
        "Café ",
    ];
    let mut x = 0x1234_5678_9abc_def0u64;
    for i in 0..500u64 {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        let p = prefixes[(x as usize) % prefixes.len()];
        let num = (x >> 8) % 2500;
        let suffix = if i % 5 == 0 {
            format!("00{num}-v{}", (x >> 20) % 20)
        } else if i % 3 == 0 {
            format!("{num} Alpha")
        } else {
            format!("{num}")
        };
        base.push(format!("{p}{suffix}"));
    }
    run_bench("order_natural_cmp_sort_500", || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..20 {
            let mut items: Vec<&str> = base.iter().map(String::as_str).collect();
            items.sort_by(|a, b| order::natural_cmp(a, b));
            for s in black_box(&items) {
                for &b in s.as_bytes() {
                    h ^= u64::from(b);
                    h = h.wrapping_mul(0x0000_0100_0000_01b3);
                }
            }
        }
        h
    });
}

fn make_input(mac_idx: usize, i: usize, needs_you: bool, rev: usize) -> RowInput {
    RowInput {
        id: format!("ws-{mac_idx}-{i:04}"),
        resource: Some(format!("res-{mac_idx}-{i:04}")),
        needs_you,
        title: format!("Workspace #{i} mac-{mac_idx}"),
        last_activity: Some(1_700_000_000.0 + (i as f64) + (rev as f64)),
        shape: (i % 3) as u8,
        payload: format!("payload-{mac_idx}-{i}-r{rev}").into_bytes(),
    }
}

fn bench_store_upsert_prepare_frame_500() {
    run_bench("store_upsert_prepare_frame_500", || {
        let store = WorkspacesList::in_memory();
        let macs: Vec<MacInfo> = (0..3)
            .map(|m| MacInfo {
                mac: format!("mac-{m}"),
                session: format!("sess-{m}"),
                state: MacState::Live,
            })
            .collect();
        store.set_macs(macs);
        for m in 0..3 {
            let count = if m == 0 { 200 } else { 150 };
            let rows: Vec<RowInput> =
                (0..count).map(|i| make_input(m, i, i % 25 == 0, 0)).collect();
            store.reset_rows(&format!("mac-{m}"), rows);
        }
        let _ = store.prepare();
        let _ = store.take_frame();

        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for step in 1..=50usize {
            let m = step % 3;
            let flip_a = (step * 7) % 150;
            let flip_b = (step * 11 + 3) % 150;
            let val_c = (step * 13 + 5) % 150;
            store.upsert_rows(
                &format!("mac-{m}"),
                vec![
                    make_input(m, flip_a, step % 2 == 1, step),
                    make_input(m, flip_b, step % 2 == 0, step),
                    make_input(m, val_c, val_c % 25 == 0, step),
                ],
            );
            let pending = store.prepare();
            h = fnv1a_u64(h, u64::from(pending));
            if let Some(frame) = store.take_frame() {
                h = fnv1a_u64(h, frame.base);
                h = fnv1a_u64(h, frame.target.plan.version);
                h = fnv1a_u64(h, frame.values.len() as u64);
                h = hash_change(h, &frame.structure);
            }
        }
        h
    });
}

fn bench_frames_prepare_take_touched_1000() {
    let needs_a: Vec<u64> = (10..30).collect();
    let pinned_a: Vec<u64> = (30..80).collect();
    let ws_a: Vec<u64> = (80..1010).collect();
    let plan_a = make_plan(1, &needs_a, &pinned_a, &ws_a);

    let mut ws_b: Vec<u64> = (130..1010).collect();
    ws_b.extend(1100..1200);
    let plan_b = make_plan(2, &needs_a, &pinned_a, &ws_b);

    let touched_a: Vec<(RowKey, bool)> = (80..380).map(|k| (RowKey(k), k % 2 == 0)).collect();
    let touched_b: Vec<(RowKey, bool)> = (130..430).map(|k| (RowKey(k), k % 3 == 0)).collect();

    run_bench("frames_prepare_take_touched_1000", || {
        let frames = Frames::new(Indexed::new(plan_a.clone()));
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for step in 0..30usize {
            let (next_plan, touched) = if step % 2 == 0 {
                (plan_b.clone(), touched_b.clone())
            } else {
                (plan_a.clone(), touched_a.clone())
            };
            frames.prepare_with(Indexed::new(next_plan), touched);
            if let Some(frame) = frames.take() {
                h = fnv1a_u64(h, frame.values.len() as u64);
                for v in &frame.values {
                    h = fnv1a_path(fnv1a_u64(h, v.key.0), v.at);
                }
                h = hash_change(h, &frame.structure);
            }
        }
        h
    });
}

fn bench_store_open_persistent_500() {
    let dir = tempfile::tempdir().expect("tempdir");
    {
        let store = WorkspacesList::open(dir.path()).expect("open");
        store.set_macs(vec![
            MacInfo { mac: "mac-0".into(), session: "s0".into(), state: MacState::Live },
            MacInfo { mac: "mac-1".into(), session: "s1".into(), state: MacState::Live },
        ]);
        for m in 0..2 {
            let rows: Vec<RowInput> = (0..250).map(|i| make_input(m, i, i % 30 == 0, 0)).collect();
            store.reset_rows(&format!("mac-{m}"), rows);
        }
        // Write two rounds of updates so the log has realistic record history.
        for rev in 1..=2 {
            for m in 0..2 {
                let rows: Vec<RowInput> =
                    (0..250).step_by(2).map(|i| make_input(m, i, i % 30 == 0, rev)).collect();
                store.upsert_rows(&format!("mac-{m}"), rows);
            }
        }
        store.flush();
    }

    run_bench("store_open_persistent_500", || {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        for _ in 0..5 {
            let store = WorkspacesList::open(dir.path()).expect("reopen");
            let shown = store.shown();
            h = fnv1a_u64(h, shown.plan.row_count() as u64);
            for s in &shown.plan.sections {
                h = fnv1a_u64(h, s.rows.len() as u64);
                for r in &s.rows {
                    for &b in r.id.as_bytes() {
                        h ^= u64::from(b);
                        h = h.wrapping_mul(0x0000_0100_0000_01b3);
                    }
                }
            }
        }
        h
    });
}

fn main() {
    bench_diff_identical_1000();
    bench_diff_steady_1000();
    bench_diff_reorder_1000();
    bench_order_natural_cmp_sort_500();
    bench_store_upsert_prepare_frame_500();
    bench_frames_prepare_take_touched_1000();
    bench_store_open_persistent_500();
}
