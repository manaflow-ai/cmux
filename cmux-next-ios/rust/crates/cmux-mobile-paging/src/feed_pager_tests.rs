use std::collections::{HashMap, HashSet};

use super::*;
use crate::edits::{self, Edit};
use crate::test_rng::Rng;

fn cards(list: &[(&str, i64)]) -> Vec<Card> {
    list.iter().map(|(id, key)| Card::new(*id, *key)).collect()
}

fn ids(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

/// The list as the Feed holds it after applying every merge's edits.
struct Drawn(Vec<String>);

impl Drawn {
    fn take(&mut self, merge: &Merge) {
        edits::apply(&mut self.0, &merge.edits, &[]);
    }
}

#[test]
fn cards_below_the_cutoff_wait_for_every_source() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.add_source("b", 0);
    let mut drawn = Drawn(Vec::new());
    // a answered down to 50; b has not answered: nothing shows yet.
    drawn.take(&pager.page("a", &cards(&[("a1", 90), ("a2", 50)]), true, 100));
    assert!(drawn.0.is_empty());
    assert_eq!(pager.cutoff(), Some(i64::MAX));
    // b answered down to 70: the cutoff is 70, so a1 (90) and b1 (80) show; a2 (50) waits.
    drawn.take(&pager.page("b", &cards(&[("b1", 80), ("b2", 70)]), true, 200));
    assert_eq!(pager.cutoff(), Some(70));
    assert_eq!(drawn.0, ids("a1 b1"));
    assert_eq!(pager.shown(), drawn.0);
    assert_eq!(pager.waiting(), 2);
    // b reaches 40: the cutoff is a's 50, so b2 (70) shows after the shown rows; a2 (50), at a's
    // own watermark, waits (a card of a's next page may share its key).
    drawn.take(&pager.page("b", &cards(&[("b3", 40)]), true, 300));
    assert_eq!(pager.cutoff(), Some(50));
    assert_eq!(drawn.0, ids("a1 b1 b2"));
    // a ends: the cutoff is b's 40, so a2 shows; b ends: everything shows.
    drawn.take(&pager.page("a", &[], false, 400));
    assert_eq!(drawn.0, ids("a1 b1 b2 a2"));
    drawn.take(&pager.page("b", &[], false, 400));
    assert_eq!(drawn.0, ids("a1 b1 b2 a2 b3"));
    assert_eq!(pager.cutoff(), None);
}

#[test]
fn a_slow_source_stops_holding_the_feed_after_three_seconds() {
    let mut pager = FeedPager::new();
    pager.add_source("fast", 0);
    pager.add_source("slow", 0);
    let mut drawn = Drawn(Vec::new());
    drawn.take(&pager.page("fast", &cards(&[("f1", 90), ("f2", 80)]), true, 100));
    drawn.take(&pager.tick(2_900));
    assert!(drawn.0.is_empty(), "under 3 s the slow source still counts");
    drawn.take(&pager.tick(3_100));
    assert_eq!(pager.counts("slow"), Some(false));
    // The fast source's watermark is the cutoff now: f1 shows, f2 (at the watermark) waits.
    assert_eq!(drawn.0, ids("f1"));
    assert_eq!(pager.wants(false), vec![Ask { source: "slow".into(), why: Why::First }]);
}

/// A source answering near 3 s cannot flap: it comes back only after two pages in a row under 1 s
/// (or a finished backfill), and one slow page keeps it out.
#[test]
fn a_source_rejoins_only_after_two_fast_pages() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.add_source("b", 0);
    pager.page("a", &cards(&[("a1", 1_000), ("a2", 900)]), true, 10);
    pager.tick(3_500);
    assert_eq!(pager.counts("b"), Some(false));
    // b answers slowly: still out, though its backfill has room.
    pager.asked("b", 3_500);
    pager.viewport(Some("a1"), Some("a1"), true);
    pager.page("b", &cards(&[("b1", 2_000)]), true, 5_000);
    assert_eq!(pager.counts("b"), Some(false));
    // One fast page: still out. A second: back.
    pager.asked("b", 5_000);
    pager.page("b", &cards(&[("b2", 1_950)]), true, 5_100);
    assert_eq!(pager.counts("b"), Some(false));
    pager.asked("b", 5_100);
    pager.page("b", &cards(&[("b3", 1_940)]), true, 5_200);
    assert_eq!(pager.counts("b"), Some(true));
}

#[test]
fn a_late_source_backfills_to_the_shown_bottom_then_counts_again() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.add_source("b", 0);
    pager.page("a", &cards(&[("a1", 100), ("a2", 90), ("a3", 80)]), true, 10);
    pager.tick(4_000);
    assert_eq!(pager.shown(), ids("a1 a2"));
    assert_eq!(pager.wants(false), vec![Ask { source: "b".into(), why: Why::First }]);
    pager.asked("b", 4_000);
    pager.page("b", &cards(&[("b1", 95)]), true, 6_000);
    // b's watermark (95) is above the shown bottom (90): it reads on.
    assert_eq!(pager.wants(false), vec![Ask { source: "b".into(), why: Why::Backfill }]);
    pager.asked("b", 6_000);
    pager.page("b", &cards(&[("b2", 85)]), true, 9_000);
    assert_eq!(pager.counts("b"), Some(true), "it reached the shown bottom");
    assert_eq!(pager.shown(), ids("a1 b1 a2"));
}

/// FEED-PAGE-8: a late card whose place is on screen waits; once the reader scrolls it off it
/// goes in, above (counted) or below (not).
#[test]
fn late_cards_never_land_on_screen() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    let rows: Vec<(String, i64)> = (0..20).map(|n| (format!("a{n}"), 1_000 - n * 10)).collect();
    let list: Vec<Card> = rows.iter().map(|(id, key)| Card::new(id.clone(), *key)).collect();
    pager.page("a", &list, false, 10);
    let mut drawn = Drawn(pager.shown());
    // The reader sees a5..a9, away from the top.
    drawn.take(&pager.viewport(Some("a5"), Some("a9"), false));
    // Late cards: one above the screen, one on it, one below.
    let merge = pager.arrive(&cards(&[("above", 985), ("on", 925), ("below", 875)]), 100);
    drawn.take(&merge);
    assert!(drawn.0.contains(&"above".to_owned()) && drawn.0.contains(&"below".to_owned()));
    assert!(!drawn.0.contains(&"on".to_owned()));
    assert_eq!(merge.pill, 1, "only the card above the reader counts");
    // Scrolled down past it: it goes in, above the reader, and counts.
    let merge = pager.viewport(Some("a12"), Some("a16"), false);
    drawn.take(&merge);
    assert_eq!(pager.shown(), drawn.0);
    assert!(drawn.0.contains(&"on".to_owned()));
    assert_eq!(merge.pill, 2);
    // Back at the top the pill clears; a new card slides in at the top.
    let merge = pager.viewport(Some("a0"), Some("a4"), true);
    assert_eq!(merge.pill, 0);
    let merge = pager.arrive(&cards(&[("new", 2_000)]), 100);
    assert_eq!(merge.edits, vec![Edit::Insert { ids: ids("new"), after: None }]);
    assert_eq!(merge.pill, 0);
    // At the top, a card for a place under the top row on screen waits.
    let merge = pager.arrive(&cards(&[("second", 1_500)]), 100);
    assert!(merge.edits.is_empty());
    assert_eq!(pager.waiting(), 1);
}

#[test]
fn keys_are_clamped_to_the_clock_plus_a_minute() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.page("a", &cards(&[("now", 10_000), ("future", 10_000_000)]), false, 10_000);
    // The future card's key is 10,000 + 60,000: still above "now", but not by hours.
    assert_eq!(pager.shown(), ids("future now"));
    pager.arrive(&cards(&[("later", 80_000)]), 30_000);
    assert_eq!(pager.shown(), ids("later future now"));
}

#[test]
fn a_page_from_a_clock_ahead_does_not_hold_the_feed() {
    let mut pager = FeedPager::new();
    pager.add_source("ahead", 0);
    pager.add_source("b", 0);
    // Every card of the first page is hours ahead: its watermark is the clamped key, so it holds
    // the cutoff at 70,000, not at hours from now.
    pager.page("ahead", &cards(&[("x1", 99_000_000), ("x2", 98_000_000)]), true, 10_000);
    pager.page("b", &cards(&[("b1", 9_000)]), true, 10_000);
    assert_eq!(pager.cutoff(), Some(70_000));
    assert_eq!(pager.shown(), Vec::<String>::new());
    pager.page("ahead", &cards(&[("x3", 5_000)]), true, 10_000);
    assert_eq!(pager.cutoff(), Some(9_000));
    assert_eq!(pager.shown(), ids("x2 x1"));
}

#[test]
fn removals_and_moved_keys() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.page("a", &cards(&[("a", 30), ("b", 20), ("c", 10)]), false, 0);
    let mut drawn = Drawn(pager.shown());
    let merge = pager.remove(&ids("b"));
    assert_eq!(merge.edits, vec![Edit::Remove(ids("b"))]);
    drawn.take(&merge);
    // c's key moved to the newest: it leaves its place and comes in at the top.
    let merge = pager.arrive(&cards(&[("c", 40)]), 0);
    drawn.take(&merge);
    assert_eq!(merge.edits[0], Edit::Remove(ids("c")));
    assert_eq!(drawn.0, ids("c a"));
    assert_eq!(pager.shown(), drawn.0);
}

#[test]
fn the_sources_holding_the_cutoff_are_read_near_the_end() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.add_source("b", 0);
    pager.page("a", &cards(&[("a1", 100)]), true, 1);
    pager.page("b", &cards(&[("b1", 50)]), true, 1);
    assert!(pager.wants(false).is_empty());
    assert_eq!(pager.wants(true), vec![Ask { source: "a".into(), why: Why::More }]);
    pager.asked("a", 2);
    assert!(pager.wants(true).is_empty(), "a owes a page");
    pager.page("a", &[], false, 3);
    assert_eq!(pager.wants(true), vec![Ask { source: "b".into(), why: Why::More }]);
}

#[test]
fn a_filter_reads_on_while_short() {
    let mut pager = FeedPager::new();
    pager.add_source("a", 0);
    pager.page("a", &cards(&[("a1", 1)]), true, 0);
    assert!(pager.reach_more(2, 10));
    assert!(!pager.reach_more(12, 10));
    pager.page("a", &[], false, 0);
    assert!(!pager.reach_more(2, 10));
}

/// One source's hidden list and how it answers: pages of random size, with a latency that may
/// flap around the 3 s line.
struct Fake {
    id: String,
    rows: Vec<Card>,
    next: usize,
    flaps: bool,
    asked_at: Option<u64>,
    latency: u64,
}

/// FEED-PAGE-8: three sources (one flapping around the 3 s line), live arrivals (some old enough
/// to be late), removals and a reader scrolling. After every call: no card twice, the list sorted
/// newest first, no card withdrawn but by a removal, and no insert inside the visible range except
/// a slide-in at the top while at the top. At the end, with every source finished and nothing on
/// screen, every card that was not removed shows.
#[test]
fn fuzz_the_merge_keeps_its_invariants() {
    for seed in 1..=40_u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let mut pager = FeedPager::new();
        let mut fakes: Vec<Fake> = Vec::new();
        let mut keys: HashMap<String, i64> = HashMap::new();
        let mut now: u64 = 1_000_000;
        for n in 0..3 {
            let count = 20 + rng.below(200);
            let mut key = 100_000;
            let rows: Vec<Card> = (0..count)
                .map(|row| {
                    key -= 1 + rng.below(500) as i64;
                    let id = format!("s{n}-{row}");
                    keys.insert(id.clone(), key);
                    Card::new(id, key)
                })
                .collect();
            fakes.push(Fake {
                id: format!("s{n}"),
                rows,
                next: 0,
                flaps: n == 2,
                asked_at: None,
                latency: 0,
            });
            pager.add_source(&format!("s{n}"), now);
        }
        let mut world = World { drawn: Vec::new(), view: None, removed: HashSet::new(), seed };
        let mut live = 0;
        for step in 0..600 {
            now += 50 + rng.below(400) as u64;
            world.take(&pager.tick(now), step);
            let near_end = rng.below(3) == 0;
            for ask in pager.wants(near_end) {
                let fake = fakes.iter_mut().find(|fake| fake.id == ask.source).expect("a source");
                if fake.asked_at.is_none() {
                    fake.asked_at = Some(now);
                    fake.latency = if fake.flaps && rng.below(2) == 0 {
                        2_500 + rng.below(1_500) as u64
                    } else {
                        rng.below(900) as u64
                    };
                    pager.asked(&ask.source, now);
                }
            }
            for fake in &mut fakes {
                if fake.asked_at.is_some_and(|at| now >= at + fake.latency) {
                    fake.asked_at = None;
                    let size = 1 + rng.below(30);
                    let end = (fake.next + size).min(fake.rows.len());
                    let page = fake.rows[fake.next..end].to_vec();
                    fake.next = end;
                    let merge = pager.page(&fake.id, &page, end < fake.rows.len(), now);
                    world.take(&merge, step);
                }
            }
            match rng.below(6) {
                0 => {
                    live += 1;
                    let id = format!("live{live}");
                    let key = 100_000 + live as i64 - rng.below(3) as i64 * 40_000;
                    keys.insert(id.clone(), key);
                    let merge = pager.arrive(&[Card::new(id, key)], now);
                    world.take(&merge, step);
                }
                1 if !world.drawn.is_empty() => {
                    let id = world.drawn[rng.below(world.drawn.len())].clone();
                    world.removed.insert(id.clone());
                    let merge = pager.remove(&[id]);
                    world.take(&merge, step);
                }
                _ if !world.drawn.is_empty() => {
                    let top = rng.below(world.drawn.len().min(40));
                    let bottom = (top + 1 + rng.below(8)).min(world.drawn.len() - 1);
                    let at_top = top == 0 && rng.below(2) == 0;
                    let (top, bottom) = (world.drawn[top].clone(), world.drawn[bottom].clone());
                    world.view = Some((top.clone(), bottom.clone(), at_top));
                    let merge = pager.viewport(Some(&top), Some(&bottom), at_top);
                    world.take(&merge, step);
                }
                _ => {}
            }
            assert_eq!(world.drawn, pager.shown(), "seed {seed} step {step}");
            let unique: HashSet<&String> = world.drawn.iter().collect();
            assert_eq!(unique.len(), world.drawn.len(), "seed {seed} step {step}: a card twice");
            for pair in world.drawn.windows(2) {
                let (a, b) = ((keys[&pair[0]], &pair[0]), (keys[&pair[1]], &pair[1]));
                assert!(a > b, "seed {seed} step {step}: {a:?} above {b:?}");
            }
        }
        // Finish every source, clear the screen, and everything not removed shows.
        world.view = None;
        let merge = pager.viewport(None, None, false);
        world.take(&merge, 9_999);
        for fake in &mut fakes {
            let rest = fake.rows[fake.next..].to_vec();
            fake.next = fake.rows.len();
            let merge = pager.page(&fake.id, &rest, false, now);
            world.take(&merge, 9_999);
        }
        let shown: HashSet<&String> = world.drawn.iter().collect();
        for id in keys.keys() {
            assert_eq!(shown.contains(id), !world.removed.contains(id), "seed {seed}: {id}");
        }
        assert_eq!(pager.waiting(), 0);
    }
}

/// The Feed as it draws: the rows, the screen, and the cards removed.
struct World {
    drawn: Vec<String>,
    view: Option<(String, String, bool)>,
    removed: HashSet<String>,
    seed: u64,
}

impl World {
    /// Applies one merge's edits one row at a time, checking each insert's place against the
    /// screen and each removal against the cards removed.
    fn take(&mut self, merge: &Merge, step: usize) {
        let seed = self.seed;
        for edit in &merge.edits {
            match edit {
                Edit::Insert { ids, after } => {
                    let mut anchor = after.clone();
                    for id in ids {
                        let places = self.view.as_ref().and_then(|(top, bottom, at_top)| {
                            let top = self.drawn.iter().position(|row| row == top)?;
                            let bottom = self.drawn.iter().position(|row| row == bottom)?;
                            Some((top, bottom, *at_top))
                        });
                        let one = Edit::Insert { ids: vec![id.clone()], after: anchor.clone() };
                        edits::apply(&mut self.drawn, std::slice::from_ref(&one), &[]);
                        let at = self.drawn.iter().position(|row| row == id).expect("inserted");
                        if let Some((top, bottom, at_top)) = places {
                            let fine = (at_top && at == 0) || at <= top || at > bottom;
                            assert!(
                                fine,
                                "seed {seed} step {step}: {id} inserted at {at}, on screen {top}..={bottom}"
                            );
                            if at_top
                                && at == 0
                                && let Some(view) = &mut self.view
                            {
                                view.0 = id.clone();
                            }
                        }
                        anchor = Some(id.clone());
                    }
                }
                Edit::Remove(ids) => {
                    for id in ids {
                        assert!(self.removed.contains(id), "seed {seed} step {step}: {id} withdrawn");
                    }
                    edits::apply(&mut self.drawn, std::slice::from_ref(edit), &[]);
                }
                other => edits::apply(&mut self.drawn, std::slice::from_ref(other), &[]),
            }
        }
    }
}
