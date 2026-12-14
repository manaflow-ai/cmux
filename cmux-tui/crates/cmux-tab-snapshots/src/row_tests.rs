//! RFD 0189: `reorder` is linear; the old scan is the oracle.

use std::time::Instant;

use super::*;

/// The old `reorder`: one scan of the rows per listed id.
fn reorder_by_scan<S: AsRef<str>>(rows: &mut Vec<Row>, order: &[S]) -> bool {
    let mut pending: Vec<Option<Row>> = std::mem::take(rows).into_iter().map(Some).collect();
    let before: Vec<String> = pending.iter().flatten().map(|r| r.tab_id.clone()).collect();
    let mut out = Vec::with_capacity(pending.len());
    for id in order {
        let id = id.as_ref();
        let slot = pending.iter_mut().find(|r| r.as_ref().is_some_and(|r| r.tab_id == id));
        if let Some(row) = slot.and_then(Option::take) {
            out.push(row);
        }
    }
    out.extend(pending.into_iter().flatten());
    let changed = out.iter().map(|r| r.tab_id.as_str()).ne(before.iter().map(String::as_str));
    *rows = out;
    changed
}

fn row(id: &str, n: u32) -> Row {
    Row { tab_id: id.to_owned(), thumb_w: n, ..Row::default() }
}

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: u64) -> u64 {
        self.next() % n.max(1)
    }
}

/// Random rows (shared ids included: `thumb_w` tells them apart) and random
/// orders (unknown and repeated ids included): the same rows, the same
/// order and the same answer as the scan.
#[test]
fn reorder_matches_the_scan_on_random_orders() {
    let mut rng = Rng(0x5EED_0189);
    for case in 0..3_000 {
        let n = rng.below(30) as usize;
        let ids = rng.below(40) + 1;
        let rows: Vec<Row> =
            (0..n).map(|i| row(&format!("t{}", rng.below(ids)), i as u32)).collect();
        let order: Vec<String> =
            (0..rng.below(40)).map(|_| format!("t{}", rng.below(ids + 5))).collect();
        let (mut a, mut b) = (rows.clone(), rows);
        let changed = reorder(&mut a, &order);
        assert_eq!(changed, reorder_by_scan(&mut b, &order), "case {case}");
        assert_eq!(a, b, "case {case}");
    }
}

/// One reorder of `n` tabs into reverse order, scan against hash:
///   cargo test --release -p cmux-tab-snapshots reorder_bench -- --ignored --nocapture
#[test]
#[ignore]
fn reorder_bench() {
    for n in [100usize, 1_000, 10_000] {
        let rows: Vec<Row> = (0..n).map(|i| row(&format!("tab-{i}"), 0)).collect();
        let order: Vec<String> = (0..n).rev().map(|i| format!("tab-{i}")).collect();
        let reps = (200_000 / n).max(3);
        let time = |f: fn(&mut Vec<Row>, &[String]) -> bool| {
            let t = Instant::now();
            for _ in 0..reps {
                let mut r = rows.clone();
                std::hint::black_box(f(&mut r, &order));
            }
            t.elapsed().as_secs_f64() * 1e6 / reps as f64
        };
        let scan_us = time(reorder_by_scan::<String>);
        let hash_us = time(reorder::<String>);
        println!("tabs {n:>6}: reorder scan {scan_us:12.1} us, hash {hash_us:9.1} us");
    }
}
