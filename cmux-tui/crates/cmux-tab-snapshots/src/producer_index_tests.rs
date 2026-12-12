//! RFD 0189: an observation finds its row in one lookup. The old
//! `rows.iter().position` is the oracle.

use std::cell::Cell;
use std::time::Instant;

use super::*;
use crate::row::Kind;

thread_local! {
    /// Rows the index visited to rebuild itself (test only).
    pub(crate) static ROWS_VISITED: Cell<usize> = const { Cell::new(0) };
}

fn visited() -> usize {
    ROWS_VISITED.with(Cell::get)
}

fn obs(id: &str, title: &str) -> Observation {
    Observation {
        tab_id: id.to_owned(),
        tab_key: String::new(),
        title: title.to_owned(),
        kind: Kind::Terminal,
        favicon: None,
        thumb: None,
        screen: None,
        frame: None,
        captured_at_ms: 1,
    }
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

/// Random observe, remove, reorder and new-epoch sequences: every tab's
/// index answers as the scan does, and the rows stay what they were.
#[test]
fn the_index_answers_as_the_scan_on_random_tab_changes() {
    for seed in 1..=40u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let mut p = Producer::new("e", 0, 16, 16);
        for step in 0..1_500 {
            let id = format!("t{}", rng.below(40));
            match rng.below(10) {
                0..=4 => {
                    p.observe(obs(&id, &format!("{}", rng.below(3))));
                }
                5 | 6 => {
                    let had = p.rows.iter().any(|r| r.tab_id == id);
                    assert_eq!(p.remove(&id), had, "seed {seed} step {step}");
                }
                7 | 8 => {
                    let n = rng.below(10) as usize;
                    let order: Vec<String> =
                        (0..n).map(|_| format!("t{}", rng.below(45))).collect();
                    p.set_order(&order);
                }
                _ => {
                    if rng.below(20) == 0 {
                        p.new_epoch(format!("e{step}"));
                    }
                }
            }
            for k in 0..45 {
                let id = format!("t{k}");
                let scan = p.rows.iter().position(|r| r.tab_id == id);
                assert_eq!(p.index_of(&id), scan, "seed {seed} step {step} {id}");
            }
        }
    }
}

/// Observing 1 000 open tabs again visits no row; a close rebuilds the
/// index once, not once per later observation.
#[test]
fn an_observation_does_not_scan_the_rows() {
    let mut p = Producer::new("e", 0, 16, 16);
    for i in 0..1_000 {
        p.observe(obs(&format!("t{i}"), "a"));
    }
    let before = visited();
    for i in 0..1_000 {
        p.observe(obs(&format!("t{i}"), "b"));
    }
    assert_eq!(visited() - before, 0);
    assert!(p.remove("t0"));
    let before = visited();
    for i in 1..1_000 {
        p.observe(obs(&format!("t{i}"), "c"));
    }
    assert_eq!(visited() - before, 999, "one rebuild of the 999 rows left");
}

/// Per-observation cost at 100, 1 000 and 10 000 open tabs (a terminal tab
/// with no images, so the lookup is most of the work):
///   cargo test --release -p cmux-tab-snapshots observe_bench -- --ignored --nocapture
#[test]
#[ignore]
fn observe_bench() {
    for n in [100usize, 1_000, 10_000] {
        let mut p = Producer::new("e", 0, 16, 16);
        let ids: Vec<String> = (0..n).map(|i| format!("tab-{i}")).collect();
        for id in &ids {
            p.observe(obs(id, "a"));
        }
        let calls = 200_000usize;
        let t = Instant::now();
        let mut found = 0usize;
        for k in 0..calls {
            let id = &ids[(k * 7919) % n];
            found += std::hint::black_box(p.rows.iter().position(|r| r.tab_id == *id)).is_some()
                as usize;
        }
        let scan_ns = t.elapsed().as_nanos() as f64 / calls as f64;
        let t = Instant::now();
        for k in 0..calls {
            let id = &ids[(k * 7919) % n];
            found += std::hint::black_box(p.index_of(id)).is_some() as usize;
        }
        let index_ns = t.elapsed().as_nanos() as f64 / calls as f64;
        let t = Instant::now();
        let observes = 20_000usize;
        for k in 0..observes {
            p.observe(obs(&ids[(k * 7919) % n], if k % 2 == 0 { "b" } else { "c" }));
        }
        let observe_ns = t.elapsed().as_nanos() as f64 / observes as f64;
        println!(
            "tabs {n:>6}: find scan {scan_ns:9.1} ns, index {index_ns:6.1} ns; whole observe (index) {observe_ns:8.1} ns ({found})"
        );
    }
}
