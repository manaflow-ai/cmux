//! The window rules on their own (`list_window.rs`): std only, so `rustc --test` runs them without
//! the daemon. Each rule has a test that fails without it. The model tests that drive a client
//! through [`compose`] under churn are in `list_window_chunk_tests.rs`.

use std::collections::{HashMap, HashSet};

use super::*;

fn ids(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

pub(super) fn refs(order: &[String]) -> Vec<&str> {
    order.iter().map(String::as_str).collect()
}

fn held(count: usize, anchor: Option<&str>, complete: bool) -> Held {
    Held { count, anchor: anchor.map(str::to_owned), complete, total: None }
}

/// The rows a client holds: each id with the digest it last read.
type HeldRows = Vec<(String, Option<u64>)>;

/// A request grown one past a bound, the bound's wire name and its size.
type BoundCase = (fn(&mut RequestSize), &'static str, usize);

fn places<'a>(order: &[&'a str]) -> HashMap<&'a str, usize> {
    order.iter().enumerate().map(|(at, id)| (*id, at)).collect()
}

#[test]
fn digest_is_fnv1a_and_round_trips_as_hex() {
    // FNV-1a 64 test vectors.
    assert_eq!(digest(b""), 0xcbf2_9ce4_8422_2325);
    assert_eq!(digest(b"a"), 0xaf63_dc4c_8601_ec8c);
    assert_eq!(digest(b"foobar"), 0x8594_4171_f739_67e8);
    let text = digest_text(digest(b"row"));
    assert_eq!(text.len(), 16);
    assert_eq!(parse_digest(&text), Some(digest(b"row")));
    for bad in ["", "xyz", "00000000000000000", "-1", "+1"] {
        assert_eq!(parse_digest(bad), None, "{bad:?}");
    }
}

#[test]
fn nothing_held_keeps_nothing() {
    let order = ids("a b c");
    assert_eq!(kept_prefix(&refs(&order), &Held::default(), 64, 0), 0);
}

#[test]
fn the_prefix_keeps_its_count() {
    let order = ids("a b c d e");
    assert_eq!(kept_prefix(&refs(&order), &held(3, Some("c"), false), 64, 0), 3);
}

/// Two rows arrive above the anchor: the prefix grows to keep it, so nothing the client holds
/// falls off the bottom.
#[test]
fn arrivals_above_the_anchor_keep_the_anchor() {
    let order = ids("x y a b c d");
    let kept = kept_prefix(&refs(&order), &held(3, Some("c"), false), 64, 0);
    assert_eq!(kept, 5);
}

/// A burst past the growth lets the anchor go: the window stays bounded.
#[test]
fn a_burst_past_the_growth_lets_the_bottom_rows_go() {
    let mut order: Vec<String> = (0..10).map(|n| format!("new{n}")).collect();
    order.extend(ids("a b c"));
    let kept = kept_prefix(&refs(&order), &held(3, Some("c"), false), 4, 0);
    assert_eq!(kept, 3);
}

/// Rows above the anchor went: the prefix keeps its length and rows below fill it.
#[test]
fn removals_above_keep_the_count() {
    let order = ids("b c d e");
    let kept = kept_prefix(&refs(&order), &held(3, Some("c"), false), 64, 0);
    assert_eq!(kept, 3);
}

#[test]
fn an_anchor_that_left_or_moved_far_keeps_the_count() {
    let order = ids("a b d e f");
    assert_eq!(kept_prefix(&refs(&order), &held(3, Some("c"), false), 64, 0), 3);
    let far = ids("a b d e f g h c");
    assert_eq!(kept_prefix(&refs(&far), &held(3, Some("c"), false), 2, 0), 3);
}

#[test]
fn a_complete_list_stays_complete() {
    let order = ids("a b c d");
    let kept = kept_prefix(&refs(&order), &held(3, Some("c"), true), 64, 0);
    assert_eq!(kept, 4);
    let kept = kept_prefix(&refs(&order), &held(3, Some("c"), false), 64, 0);
    assert_eq!(kept, 3);
}

#[test]
fn a_complete_list_grows_by_at_most_the_growth() {
    let order: Vec<String> = (0..20).map(|n| format!("r{n}")).collect();
    let kept = kept_prefix(&refs(&order), &held(2, Some("r1"), true), 8, 0);
    assert_eq!(kept, 10);
}

#[test]
fn the_prefix_never_passes_the_list() {
    let order = ids("a b");
    assert_eq!(kept_prefix(&refs(&order), &held(9, None, false), 64, 0), 2);
    assert_eq!(kept_prefix(&refs(&order), &held(1, None, false), 64, 9), 2);
}

/// Reader protection: a burst of any size above the reader keeps every row through
/// `through`, past the growth bound.
#[test]
fn the_reader_keeps_its_rows_through_any_burst() {
    for burst in [65, 200, 500] {
        let mut order: Vec<String> = (0..burst).map(|n| format!("new{n}")).collect();
        order.extend((0..300).map(|n| format!("r{n}")));
        let order = refs(&order);
        let keep = Keep { focus: Some("r100".into()), through: Some("r160".into()), below: 60 };
        let floor = keep.floor(&places(&order));
        assert_eq!(floor, burst + 161);
        // The prefix held 200 rows ending at r199; the burst is past the growth (64).
        let kept = kept_prefix(&order, &held(200, Some("r199"), false), 64, floor);
        assert!(kept >= burst + 161, "burst {burst}: kept {kept}");
    }
}

/// `through` left: the floor is `below` rows under `focus`; both gone: no floor.
#[test]
fn the_floor_falls_back_to_the_focus() {
    let order = ids("a b c d e f g");
    let order = refs(&order);
    let keep = Keep { focus: Some("b".into()), through: Some("gone".into()), below: 3 };
    assert_eq!(keep.floor(&places(&order)), 5);
    let keep = Keep { focus: Some("gone".into()), through: None, below: 3 };
    assert_eq!(keep.floor(&places(&order)), 0);
    let keep = Keep { focus: Some("a".into()), through: None, below: 10_000 };
    assert_eq!(keep.floor(&places(&order)), 1 + MAX_BELOW);
}

/// A row is its id and a version: the bytes `compose` builds and digests.
fn row(id: &str, versions: &HashMap<String, u64>) -> Vec<u8> {
    format!("{id}:{}", versions.get(id).copied().unwrap_or_default()).into_bytes()
}

struct Fixture {
    order: Vec<String>,
    versions: HashMap<String, u64>,
    sticky: Vec<usize>,
    needed: Vec<usize>,
    sticky_digest: u64,
    groups_digest: u64,
}

impl Fixture {
    fn new(order: &str) -> Self {
        Self {
            order: ids(order),
            versions: HashMap::new(),
            sticky: Vec::new(),
            needed: Vec::new(),
            sticky_digest: 1,
            groups_digest: 2,
        }
    }

    fn digest_of(&self, id: &str) -> u64 {
        digest(&row(id, &self.versions))
    }

    fn compose(&self, ask: &Ask<'_>, exists: &[&str]) -> Composed {
        let order = refs(&self.order);
        let listing = Listing {
            order: &order,
            sticky: &self.sticky,
            needed: &self.needed,
            keyed_end: None,
            sticky_digest: self.sticky_digest,
            groups_digest: self.groups_digest,
        };
        compose(&listing, ask, |id| exists.contains(&id), |at| row(order[at], &self.versions))
    }

    /// What a client holds after reading the whole list: its chunks, every row listed current.
    fn holding(&self) -> (Held, Vec<Chunk>, HeldRows) {
        let held = Held {
            count: self.order.len(),
            anchor: self.order.last().cloned(),
            complete: true,
            total: Some(self.order.len()),
        };
        let rows = self.order.iter().map(|id| (id.clone(), Some(self.digest_of(id)))).collect();
        (held, chunks_of(&refs(&self.order)), rows)
    }
}

fn ask<'a>(
    limit: usize,
    held: &'a Held,
    chunks: &'a [Chunk],
    rows: &'a [(String, Option<u64>)],
    fixture: &Fixture,
) -> Ask<'a> {
    Ask {
        limit,
        held,
        keep: None,
        chunks,
        rows,
        sticky_digest: Some(fixture.sticky_digest),
        groups_digest: Some(fixture.groups_digest),
    }
}

/// "Unchanged" is computed from built rows: a quiet list answers only that, and building the
/// listed rows is the whole cost.
#[test]
fn a_quiet_check_is_unchanged_from_the_rows_it_built() {
    let fixture = Fixture::new("a b c d");
    let (held, chunks, rows) = fixture.holding();
    let reply = fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &[]);
    assert!(reply.unchanged, "{reply:?}");
    assert_eq!(reply.built, 4);
    assert!(reply.bodies.is_empty() && reply.segments.is_none());
}

/// One listed row's content moved: its body comes, nothing else, and the reply is not unchanged.
#[test]
fn a_changed_listed_row_sends_its_body_alone() {
    let mut fixture = Fixture::new("a b c d");
    let (held, chunks, rows) = fixture.holding();
    fixture.versions.insert("c".into(), 1);
    let reply = fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &[]);
    assert!(!reply.unchanged);
    assert_eq!(reply.bodies.len(), 1);
    assert_eq!((reply.bodies[0].at, reply.bodies[0].place), (2, Place::Prefix));
    // The body is the row as built, and its digest is the digest of those bytes.
    assert_eq!(reply.bodies[0].bytes, row("c", &fixture.versions));
    assert_eq!(reply.bodies[0].digest, digest(&reply.bodies[0].bytes));
    assert_eq!(reply.bodies[0].digest, fixture.digest_of("c"));
    assert!(reply.segments.is_none());
}

/// A changed sticky list or groups list is a change, even when every row is the same.
#[test]
fn the_sticky_and_groups_digests_are_checked() {
    // The client asks with the digests it was last given (the fixture's as it was).
    let before = Fixture::new("a b c");
    let (held, chunks, rows) = before.holding();
    let asked = ask(0, &held, &chunks, &rows, &before);
    assert!(before.compose(&asked, &[]).unchanged);
    let mut fixture = Fixture::new("a b c");
    fixture.sticky_digest = 9;
    let reply = fixture.compose(&asked, &[]);
    assert!(!reply.unchanged && reply.sticky_changed && !reply.groups_changed, "{reply:?}");
    let mut fixture = Fixture::new("a b c");
    fixture.groups_digest = 9;
    let reply = fixture.compose(&asked, &[]);
    assert!(!reply.unchanged && reply.groups_changed && !reply.sticky_changed, "{reply:?}");
}

/// A sticky row past the prefix that the client does not list enters with its body; a needed one
/// too, each with its place.
#[test]
fn sticky_and_needed_rows_enter_with_their_bodies() {
    let mut fixture = Fixture::new("a b c d e f");
    fixture.sticky = vec![4];
    fixture.needed = vec![5];
    let held = Held { count: 2, anchor: Some("b".into()), complete: false, total: None };
    let order = refs(&fixture.order);
    let chunks = chunks_of(&order[..2]);
    let rows = vec![("a".to_owned(), Some(fixture.digest_of("a")))];
    // The client's sticky list is not the daemon's (it never had row 4 as sticky).
    let mut asked = ask(0, &held, &chunks, &rows, &fixture);
    asked.sticky_digest = None;
    let reply = fixture.compose(&asked, &[]);
    let placed: Vec<(usize, Place)> =
        reply.bodies.iter().map(|body| (body.at, body.place)).collect();
    assert!(placed.contains(&(4, Place::Sticky)), "{placed:?}");
    assert!(placed.contains(&(5, Place::Needed)), "{placed:?}");
    assert!(!reply.unchanged);
    assert_eq!(reply.count, 2);
}

/// `left` says why: gone from the list, left out by the query, or past the window's edge.
#[test]
fn listed_rows_that_leave_say_why() {
    let fixture = Fixture::new("a b c d e");
    let held = Held { count: 2, anchor: Some("b".into()), complete: false, total: None };
    let order = refs(&fixture.order);
    let chunks = chunks_of(&order[..2]);
    let rows: Vec<(String, Option<u64>)> = ["a", "gone", "hidden", "e"]
        .iter()
        .map(|id| ((*id).to_owned(), Some(fixture.digest_of(id))))
        .collect();
    let reply = fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &["hidden"]);
    assert_eq!(
        reply.left,
        vec![
            ("gone".to_owned(), Left::Closed),
            ("hidden".to_owned(), Left::Filtered),
            ("e".to_owned(), Left::Outside),
        ]
    );
}

/// A row added at the end of a list the client held whole comes to it.
#[test]
fn a_complete_list_takes_a_row_added_at_its_end() {
    let mut fixture = Fixture::new("a b c");
    let (held, chunks, rows) = fixture.holding();
    fixture.order.push("d".into());
    let reply = fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &[]);
    assert!(!reply.unchanged);
    assert_eq!(reply.count, 4);
    assert_eq!(
        reply.segments,
        Some(vec![Segment::Chunks { from: 0, to: 0 }, Segment::Ids(ids("d"))])
    );
    assert_eq!(reply.bodies.iter().map(|body| body.at).collect::<Vec<_>>(), vec![3]);
}

/// A page reads `limit` rows past the prefix, and only those are built besides the listed rows.
#[test]
fn a_page_builds_only_its_rows_and_the_listed_ones() {
    let fixture = Fixture::new(&(0..100).map(|n| format!("r{n} ")).collect::<String>());
    let held = Held { count: 40, anchor: Some("r39".into()), complete: false, total: None };
    let order = refs(&fixture.order);
    let chunks = chunks_of(&order[..40]);
    let rows: Vec<(String, Option<u64>)> =
        order[30..40].iter().map(|id| ((*id).to_owned(), Some(fixture.digest_of(id)))).collect();
    let reply = fixture.compose(&ask(20, &held, &chunks, &rows, &fixture), &[]);
    assert_eq!(reply.count, 60);
    assert_eq!(reply.built, 10 + 20);
    let sent: Vec<usize> = reply.bodies.iter().map(|body| body.at).collect();
    assert_eq!(sent, (40..60).collect::<Vec<_>>());
}

/// Real ids and the 1 MiB bound: a prefix whose chunks all changed (the order reversed) costs its
/// ids; past the bound the prefix is cut, but never above the reader's floor.
#[test]
fn the_reply_bound_cuts_the_prefix_but_never_above_the_reader() {
    let order: Vec<String> = (0..30_000).map(|n| format!("ws_{n:032x}")).collect();
    let held_order: Vec<String> = order.iter().rev().cloned().collect();
    let chunks = chunks_of(&refs(&held_order));
    let held =
        Held { count: 30_000, anchor: held_order.last().cloned(), complete: true, total: None };
    let fixture = Fixture {
        order: order.clone(),
        versions: HashMap::new(),
        sticky: Vec::new(),
        needed: Vec::new(),
        sticky_digest: 1,
        groups_digest: 2,
    };
    let reply = fixture.compose(&ask(0, &held, &chunks, &[], &fixture), &[]);
    let ids_bytes: usize = match reply.segments.as_deref() {
        Some([Segment::Ids(ids)]) => ids.iter().map(|id| id.len() + 3).sum(),
        other => panic!("{other:?}"),
    };
    assert!(reply.count < 30_000, "{}", reply.count);
    assert!(ids_bytes <= MAX_REPLY_BYTES - WINDOW_ROW_BYTES, "{ids_bytes}");
    // The reader is at row 25,000: its rows go, whatever they cost.
    let keep = Keep {
        focus: Some(order[25_000].clone()),
        through: Some(order[25_100].clone()),
        below: 100,
    };
    let mut with_reader = ask(0, &held, &chunks, &[], &fixture);
    with_reader.keep = Some(&keep);
    let reply = fixture.compose(&with_reader, &[]);
    assert!(reply.count >= 25_101, "{}", reply.count);
}

/// A body that does not fit is stale and the client keeps what it has; the first always goes.
#[test]
fn bodies_past_the_budget_are_stale() {
    let mut fixture = Fixture::new("a b c");
    let (held, chunks, rows) = fixture.holding();
    // Each row 200 KiB: one fits in 256 KiB.
    for id in ["a", "b", "c"] {
        fixture.versions.insert(id.to_owned(), 1);
    }
    let order = refs(&fixture.order);
    let listing = Listing {
        order: &order,
        sticky: &[],
        needed: &[],
        keyed_end: None,
        sticky_digest: fixture.sticky_digest,
        groups_digest: fixture.groups_digest,
    };
    let reply = compose(
        &listing,
        &ask(0, &held, &chunks, &rows, &fixture),
        |_| false,
        |at| {
            let mut bytes = row(order[at], &fixture.versions);
            bytes.resize(200 * 1024, b' ');
            bytes
        },
    );
    assert_eq!(reply.bodies.len(), 1);
    assert_eq!(reply.stale.len(), 2);
    assert!(!reply.unchanged);
}

/// The parse bounds (3.1): each part at its bound passes, one past it is refused and named.
#[test]
fn a_request_past_a_bound_is_refused_by_name() {
    let at_bounds = RequestSize {
        chunks: MAX_CHUNKS,
        rows: MAX_ROWS,
        need: MAX_NEED,
        pending_sessions: MAX_SESSIONS,
        match_sessions: MAX_SESSIONS,
    };
    assert_eq!(check_request(&at_bounds), Ok(()));
    assert_eq!(check_request(&RequestSize::default()), Ok(()));
    let cases: [BoundCase; 5] = [
        (|size| size.chunks += 1, "prefix", MAX_CHUNKS),
        (|size| size.rows += 1, "rows", MAX_ROWS),
        (|size| size.need += 1, "need", MAX_NEED),
        (|size| size.pending_sessions += 1, "pending_sessions", MAX_SESSIONS),
        (|size| size.match_sessions += 1, "match_sessions", MAX_SESSIONS),
    ];
    for (grow, field, most) in cases {
        let mut size = at_bounds;
        grow(&mut size);
        let refused = check_request(&size).expect_err(field);
        assert_eq!(refused, OverBound { field, got: most + 1, most });
        assert_eq!(
            refused.to_string(),
            format!("window.{field} has {} entries; at most {most}", most + 1)
        );
    }
    // The bounds: 4,096 chunks, 512 rows, 64 need ids, 256 sessions.
    assert_eq!((MAX_CHUNKS, MAX_ROWS, MAX_NEED, MAX_SESSIONS), (4_096, 512, 64, 256));
}

#[test]
fn the_page_limit_defaults_to_40_and_is_at_most_200() {
    assert_eq!(page_limit(None), DEFAULT_LIMIT);
    assert_eq!(DEFAULT_LIMIT, 40);
    assert_eq!(page_limit(Some(0)), 0);
    assert_eq!(page_limit(Some(17)), 17);
    assert_eq!(page_limit(Some(201)), MAX_LIMIT);
    assert_eq!(page_limit(Some(u64::MAX)), MAX_LIMIT);
}

#[test]
fn places_and_reasons_have_their_wire_names() {
    let places: Vec<&str> = [Place::Prefix, Place::Sticky, Place::Needed].map(Place::wire).to_vec();
    assert_eq!(places, ["prefix", "sticky", "needed"]);
    let reasons: Vec<&str> = [Left::Closed, Left::Filtered, Left::Outside].map(Left::wire).to_vec();
    assert_eq!(reasons, ["closed", "filtered", "outside"]);
}

/// Bodies the client holds as they are cost nothing, so they do not use up "the first body
/// always goes": a page row bigger than the whole budget after them still comes, and the read
/// makes progress.
#[test]
fn a_huge_page_row_after_current_rows_still_comes() {
    let fit = fit_bodies(&[(0, false), (0, false), (WINDOW_ROW_BYTES * 2, true)], WINDOW_ROW_BYTES);
    assert_eq!(fit, Fit { send: vec![0, 1, 2], stale: Vec::new(), page: 1 });
    let fixture = Fixture::new("a b c");
    let held = Held { count: 2, anchor: Some("b".into()), complete: false, total: None };
    let order = refs(&fixture.order);
    let chunks = chunks_of(&order[..2]);
    let rows: Vec<(String, Option<u64>)> =
        ["a", "b"].iter().map(|id| ((*id).to_owned(), Some(fixture.digest_of(id)))).collect();
    let listing = Listing {
        order: &order,
        sticky: &[],
        needed: &[],
        keyed_end: None,
        sticky_digest: fixture.sticky_digest,
        groups_digest: fixture.groups_digest,
    };
    let reply = compose(
        &listing,
        &ask(1, &held, &chunks, &rows, &fixture),
        |_| false,
        |at| {
            let mut bytes = row(order[at], &fixture.versions);
            if at == 2 {
                bytes.resize(WINDOW_ROW_BYTES + 1, b' ');
            }
            bytes
        },
    );
    assert_eq!(reply.count, 3, "{reply:?}");
    assert_eq!(reply.bodies.iter().map(|body| body.at).collect::<Vec<_>>(), vec![2]);
}

/// Every place of `order` from `from` to `to`, listed with its current digest.
fn listed(fixture: &Fixture, from: usize, to: usize) -> Vec<(String, Option<u64>)> {
    fixture.order[from..to].iter().map(|id| (id.clone(), Some(fixture.digest_of(id)))).collect()
}

fn numbered(count: usize) -> Fixture {
    Fixture::new(&(0..count).map(|n| format!("r{n} ")).collect::<String>())
}

/// While the sticky list stands, a read that lists none of the sticky rows (a band move) builds
/// none of them; when it changed, the ones the client does not list come with their bodies.
#[test]
fn unlisted_sticky_rows_are_built_only_when_the_sticky_list_changed() {
    let mut fixture = numbered(300);
    fixture.sticky = vec![0, 1, 2];
    let (held, chunks, _) = fixture.holding();
    let band = listed(&fixture, 100, 110);
    let reply = fixture.compose(&ask(0, &held, &chunks, &band, &fixture), &[]);
    assert_eq!(reply.built, 10, "{reply:?}");
    assert!(reply.bodies.is_empty() && reply.stale.is_empty() && reply.segments.is_none());
    // Not "unchanged": the client did not list its sticky rows, so it cannot be told they are
    // current.
    assert!(!reply.unchanged);
    let mut all = listed(&fixture, 0, 3);
    all.extend(band.iter().cloned());
    assert!(fixture.compose(&ask(0, &held, &chunks, &all, &fixture), &[]).unchanged);
    let mut changed = ask(0, &held, &chunks, &band, &fixture);
    changed.sticky_digest = Some(7);
    let reply = fixture.compose(&changed, &[]);
    assert_eq!(reply.built, 13);
    let sent: Vec<usize> = reply.bodies.iter().map(|body| body.at).collect();
    assert_eq!(sent, vec![0, 1, 2]);
    assert!(reply.sticky_changed && !reply.unchanged);
}

/// A row added past an incomplete prefix changes `total`: the check is not unchanged, and the
/// prefix stays as it was.
#[test]
fn a_row_added_past_an_incomplete_prefix_is_a_change() {
    let mut fixture = numbered(10);
    let order = refs(&fixture.order);
    let chunks = chunks_of(&order[..5]);
    let held = Held { count: 5, anchor: Some("r4".into()), complete: false, total: Some(10) };
    let rows = listed(&fixture, 0, 5);
    assert!(fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &[]).unchanged);
    fixture.order.push("r10".into());
    let reply = fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &[]);
    assert!(!reply.unchanged, "{reply:?}");
    assert_eq!((reply.count, reply.total), (5, 11));
    assert!(reply.segments.is_none() && reply.bodies.is_empty());
}

/// A listed row that closed is a change on its own: nothing else moved, and the reply is not
/// unchanged, because it says the row left.
#[test]
fn a_listed_row_that_closed_alone_is_a_change() {
    let fixture = Fixture::new("a b c");
    let (held, chunks, mut rows) = fixture.holding();
    rows.push(("gone".to_owned(), Some(1)));
    let reply = fixture.compose(&ask(0, &held, &chunks, &rows, &fixture), &[]);
    assert_eq!(reply.left, vec![("gone".to_owned(), Left::Closed)]);
    assert!(!reply.unchanged && reply.segments.is_none() && reply.bodies.is_empty());
}

/// The compose of `fixture` with a key bound (`keyed_end`) for the request's anchor.
fn compose_keyed(fixture: &Fixture, ask: &Ask<'_>, keyed_end: Option<usize>) -> Composed {
    let order = refs(&fixture.order);
    let listing = Listing {
        order: &order,
        sticky: &[],
        needed: &[],
        keyed_end,
        sticky_digest: fixture.sticky_digest,
        groups_digest: fixture.groups_digest,
    };
    compose(&listing, ask, |_| false, |at| row(order[at], &fixture.versions))
}

/// A keyed list (newest first, by a key that never changes): with the anchor's row gone, the key
/// bound keeps every held row keyed before it, through changed chunks; without it the prefix only
/// keeps its count and a held row falls out.
#[test]
fn a_keyed_prefix_holds_when_its_anchor_row_is_gone() {
    // Held: a b c (keys 3 4 5). Now: two arrivals above (keys 1 2), and c is gone.
    let before = ids("a b c");
    let held = Held { count: 3, anchor: Some("c".into()), complete: false, total: Some(5) };
    let chunks = chunks_of(&refs(&before));
    let fixture = Fixture::new("n1 n2 a b d e");
    let end = keyed_end(&[1, 2, 3, 4, 6, 7], &5);
    assert_eq!(end, 4);
    let asked = ask(0, &held, &chunks, &[], &fixture);
    let keyed = compose_keyed(&fixture, &asked, Some(end));
    assert_eq!(keyed.count, 4, "{keyed:?}");
    let held_rows = [before];
    assert_eq!(expand(&held_rows, keyed.segments.as_deref()), ids("n1 n2 a b"));
    let plain = compose_keyed(&fixture, &asked, None);
    assert_eq!(plain.count, 3, "without the key the prefix keeps only its count");
}

/// The band follows the reader: a row a changed chunk brought near a deep reader comes with its
/// body, and an arrival far above it comes as an id only.
#[test]
fn a_row_brought_near_a_deep_reader_comes_with_its_body() {
    let before = numbered(300);
    let (held, chunks, _) = before.holding();
    let mut fixture = numbered(300);
    fixture.order.insert(205, "near".into());
    fixture.order.insert(10, "far".into());
    // The client checks its band: 100 rows each side of r200, as it held them.
    let band = listed(&before, 100, 300);
    let keep = Keep { focus: Some("r200".into()), through: Some("r220".into()), below: 20 };
    let mut asked = ask(0, &held, &chunks, &band, &fixture);
    asked.keep = Some(&keep);
    let reply = fixture.compose(&asked, &[]);
    let sent: Vec<&str> = reply.bodies.iter().map(|body| fixture.order[body.at].as_str()).collect();
    assert_eq!(sent, vec!["near"], "{reply:?}");
    assert_eq!(reply.count, 302);
}

/// With the reader's top row gone, the band centres on `through`, not on the top of the list.
#[test]
fn the_band_centres_on_through_when_the_focus_left() {
    let before = numbered(300);
    let (held, chunks, _) = before.holding();
    let mut fixture = numbered(300);
    fixture.order.retain(|id| id != "r200");
    fixture.order.insert(215, "near".into());
    fixture.order.insert(3, "top".into());
    let keep = Keep { focus: Some("r200".into()), through: Some("r220".into()), below: 20 };
    let mut asked = ask(0, &held, &chunks, &[], &fixture);
    asked.keep = Some(&keep);
    let reply = fixture.compose(&asked, &[]);
    let sent: HashSet<&str> =
        reply.bodies.iter().map(|body| fixture.order[body.at].as_str()).collect();
    assert!(sent.contains("near"), "{sent:?}");
    assert!(!sent.contains("top"), "{sent:?}");
}

/// A `through` that moved above the reader (it was pinned) does not shrink what is kept below
/// the reader's top row.
#[test]
fn a_through_above_the_reader_keeps_the_rows_below_the_focus() {
    let order = ids("a b c d e f g h");
    let order = refs(&order);
    let keep = Keep { focus: Some("e".into()), through: Some("b".into()), below: 2 };
    assert_eq!(keep.floor(&places(&order)), 4 + 1 + 2);
}

/// A chunk that names no row is never kept: a row at its `first` place is still described.
#[test]
fn a_chunk_of_no_rows_is_never_kept() {
    let prefix = ids("r0 r1 r2 r3 r4 r5 r6 r7");
    let bad = Chunk { first: "r6".into(), last: "r5".into(), rows: 0, hash: ids_hash([]) };
    let segments = segments(std::slice::from_ref(&bad), &refs(&prefix));
    assert_eq!(segments, Some(vec![Segment::Ids(prefix)]));
}

/// A page read moves even when the listed rows changed past the budget: the page's first row
/// goes before them.
#[test]
fn a_page_read_moves_past_band_churn() {
    let mut fixture = numbered(10);
    let order_before = refs(&fixture.order);
    let chunks = chunks_of(&order_before[..5]);
    let held = Held { count: 5, anchor: Some("r4".into()), complete: false, total: Some(10) };
    let rows = listed(&fixture, 0, 5);
    for id in ["r0", "r1", "r2", "r3", "r4"] {
        fixture.versions.insert(id.to_owned(), 1);
    }
    let order = refs(&fixture.order);
    let listing = Listing {
        order: &order,
        sticky: &[],
        needed: &[],
        keyed_end: None,
        sticky_digest: fixture.sticky_digest,
        groups_digest: fixture.groups_digest,
    };
    let reply = compose(
        &listing,
        &ask(3, &held, &chunks, &rows, &fixture),
        |_| false,
        |at| {
            let mut bytes = row(order[at], &fixture.versions);
            if at < 5 {
                bytes.resize(200 * 1024, b' ');
            }
            bytes
        },
    );
    assert!(reply.count > 5, "{reply:?}");
    assert!(reply.bodies.iter().any(|body| body.at == 5));
}
