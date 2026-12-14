use std::collections::{BTreeMap, BTreeSet};
use std::time::Instant;

use super::{EXAMINED, SlotIndex};

/// A slot as the index sees it: `HostTab::browser` and its open surfaces.
#[derive(Default)]
struct Fake {
    browser: Option<i32>,
    surfaces: BTreeSet<u32>,
}

fn holds_browser(s: &Fake, b: i32) -> bool {
    s.browser == Some(b)
}

fn holds_surface(s: &Fake, id: u32) -> bool {
    s.surfaces.contains(&id)
}

/// The old code: `slots.values_mut().find(..)`.
fn scan<K: Copy>(slots: &BTreeMap<u32, Fake>, id: K, m: impl Fn(&Fake, K) -> bool) -> Option<u32> {
    slots.iter().find(|(_, s)| m(s, id)).map(|(k, _)| *k)
}

/// A small deterministic generator (this crate has no rand dependency).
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

/// Random tab lives: tabs open, their browser comes and goes, popups open and
/// close, tabs close (half the time without `forget_slot`, so stale entries
/// must repair themselves). Every lookup answers as the scan does.
#[test]
fn the_index_answers_as_the_scan_on_random_tab_lives() {
    for seed in 1..=60u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        let mut slots: BTreeMap<u32, Fake> = BTreeMap::new();
        let mut browsers = SlotIndex::<i32>::default();
        let mut surfaces = SlotIndex::<u32>::default();
        let (mut next_key, mut next_browser, mut next_surface) = (1u32, 1i32, 1u32);
        for _ in 0..2_000 {
            let keys: Vec<u32> = slots.keys().copied().collect();
            let pick = |rng: &mut Rng| keys.get(rng.below(keys.len() as u64) as usize).copied();
            match rng.below(10) {
                0 => {
                    slots.insert(next_key, Fake::default());
                    next_key += 1;
                }
                1 => {
                    if let Some(k) = pick(&mut rng) {
                        slots.remove(&k);
                        if rng.below(2) == 0 {
                            browsers.forget_slot(k);
                            surfaces.forget_slot(k);
                        }
                    }
                }
                2 => {
                    if let Some(k) = pick(&mut rng) {
                        let s = slots.get_mut(&k).unwrap();
                        s.browser = if s.browser.is_some() { None } else { Some(next_browser) };
                        next_browser += 1;
                    }
                }
                3 => {
                    if let Some(k) = pick(&mut rng) {
                        slots.get_mut(&k).unwrap().surfaces.insert(next_surface);
                        next_surface += 1;
                    }
                }
                4 => {
                    if let Some(k) = pick(&mut rng) {
                        let s = slots.get_mut(&k).unwrap();
                        if let Some(id) = s.surfaces.iter().next().copied() {
                            s.surfaces.remove(&id);
                        }
                    }
                }
                5..=7 => {
                    let b = rng.below(next_browser as u64 + 2) as i32;
                    assert_eq!(
                        browsers.find(&slots, b, holds_browser),
                        scan(&slots, b, holds_browser),
                        "seed {seed} browser {b}"
                    );
                }
                _ => {
                    let id = rng.below(u64::from(next_surface) + 2) as u32;
                    assert_eq!(
                        surfaces.find(&slots, id, holds_surface),
                        scan(&slots, id, holds_surface),
                        "seed {seed} surface {id}"
                    );
                }
            }
        }
    }
}

/// `n` slots, each with a browser (id = key) and one popup surface.
fn host(n: u32) -> BTreeMap<u32, Fake> {
    (1..=n)
        .map(|k| (k, Fake { browser: Some(k as i32), surfaces: BTreeSet::from([k + 10_000]) }))
        .collect()
}

#[test]
fn a_callback_examines_one_slot_however_many_tabs_are_open() {
    let slots = host(1_000);
    let mut browsers = SlotIndex::<i32>::default();
    let mut surfaces = SlotIndex::<u32>::default();
    // A browser's first callback scans once and learns it.
    browsers.find(&slots, 1_000, holds_browser);
    surfaces.find(&slots, 11_000, holds_surface);
    for _ in 0..100 {
        EXAMINED.with(|c| c.set(0));
        assert_eq!(browsers.find(&slots, 1_000, holds_browser), Some(1_000));
        assert_eq!(surfaces.find(&slots, 11_000, holds_surface), Some(1_000));
        assert_eq!(EXAMINED.with(|c| c.get()), 2);
    }
}

#[test]
fn a_closed_tab_leaves_no_entries() {
    let mut slots = host(3);
    let mut browsers = SlotIndex::<i32>::default();
    for b in 1..=3 {
        browsers.find(&slots, b, holds_browser);
    }
    assert_eq!(browsers.len(), 3);
    slots.remove(&2);
    browsers.forget_slot(2);
    assert_eq!(browsers.len(), 2);
    assert_eq!(browsers.find(&slots, 2, holds_browser), None);
}

/// Per-callback lookup cost at 10, 100 and 1 000 open tabs, scan against
/// index:
///   cargo test --release --lib slot_lookup_bench -- --ignored --nocapture
#[test]
#[ignore]
fn slot_lookup_bench() {
    const CALLS: u32 = 2_000_000;
    for n in [10u32, 100, 1_000] {
        let slots = host(n);
        let t = Instant::now();
        let mut sum = 0u64;
        for i in 0..CALLS {
            let b = (i % n + 1) as i32;
            sum += u64::from(std::hint::black_box(scan(&slots, b, holds_browser)).unwrap());
        }
        let scan_ns = t.elapsed().as_nanos() as f64 / f64::from(CALLS);
        let mut index = SlotIndex::<i32>::default();
        let t = Instant::now();
        for i in 0..CALLS {
            let b = (i % n + 1) as i32;
            sum += u64::from(std::hint::black_box(index.find(&slots, b, holds_browser)).unwrap());
        }
        let index_ns = t.elapsed().as_nanos() as f64 / f64::from(CALLS);
        println!(
            "slots {n:>5}: scan {scan_ns:8.1} ns/callback, index {index_ns:6.1} ns/callback ({sum})"
        );
    }
}
