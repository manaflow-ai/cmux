//! The held prefix as chunks, the body budget, and the model (`list_window.rs`): std only. Each
//! rule has a test that fails without it; `model_*` runs a client through [`compose`] (the
//! daemon's own reply) against a list that changes between and during its pages, and checks after
//! every reply that its prefix is exactly the list's first `count` ids with none twice, every
//! sticky row is held, every row it listed that is still in the window has a current body unless
//! the reply named it stale, and the reader's rows never left.

use std::collections::{HashMap, HashSet};

use super::tests::refs;
use super::*;

fn names(count: usize) -> Vec<String> {
    (0..count).map(|n| format!("r{n}")).collect()
}

fn owned(rows: &[&str]) -> Vec<String> {
    rows.iter().map(|id| (*id).to_owned()).collect()
}

fn held_chunks(prefix: &[String]) -> Vec<Vec<String>> {
    prefix.chunks(CHUNK_ROWS).map(<[String]>::to_vec).collect()
}

/// What a client holding `before` holds after the reply that describes `after`.
fn round_trip(before: &[String], after: &[String]) -> (Option<Vec<Segment>>, Vec<String>) {
    let chunks = chunks_of(&refs(before));
    let segments = segments(&chunks, &refs(after));
    let expanded = expand(&held_chunks(before), segments.as_deref());
    (segments, expanded)
}

#[test]
fn ids_hash_is_fnv1a_over_lines() {
    assert_eq!(ids_hash([]), 0xcbf2_9ce4_8422_2325);
    assert_eq!(ids_hash(["a"]), digest(b"a\n"));
    assert_eq!(ids_hash(["a", "b"]), digest(b"a\nb\n"));
    // The line ends keep ids apart: "ab" is not "a" then "b".
    assert_ne!(ids_hash(["ab"]), ids_hash(["a", "b"]));
}

#[test]
fn a_prefix_is_cut_into_runs_from_the_top() {
    let prefix = names(CHUNK_ROWS * 2 + 5);
    let chunks = chunks_of(&refs(&prefix));
    let sizes: Vec<usize> = chunks.iter().map(|chunk| chunk.rows).collect();
    assert_eq!(sizes, vec![CHUNK_ROWS, CHUNK_ROWS, 5]);
    assert_eq!(chunks[1].first, format!("r{CHUNK_ROWS}"));
    assert_eq!(chunks[2].last, format!("r{}", CHUNK_ROWS * 2 + 4));
    assert!(chunks_of(&[]).is_empty());
}

#[test]
fn a_prefix_that_stands_sends_nothing() {
    let prefix = names(200);
    assert_eq!(segments(&chunks_of(&refs(&prefix)), &refs(&prefix)), None);
    assert_eq!(segments(&[], &[]), None);
}

#[test]
fn a_page_keeps_every_chunk_and_names_the_new_rows() {
    let before = names(100);
    let mut after = before.clone();
    after.extend(owned(&["n1", "n2"]));
    let (segments, expanded) = round_trip(&before, &after);
    assert_eq!(
        segments,
        Some(vec![Segment::Chunks { from: 0, to: 1 }, Segment::Ids(owned(&["n1", "n2"]))])
    );
    assert_eq!(expanded, after);
}

#[test]
fn a_row_inserted_in_a_chunk_resends_that_chunk_alone() {
    let before = names(CHUNK_ROWS * 3);
    let mut after = before.clone();
    after.insert(CHUNK_ROWS + 3, "new".to_owned());
    let (segments, expanded) = round_trip(&before, &after);
    let segments = segments.expect("a change");
    assert_eq!(segments.len(), 3);
    assert_eq!(segments[0], Segment::Chunks { from: 0, to: 0 });
    assert!(matches!(&segments[1], Segment::Ids(ids) if ids.len() == CHUNK_ROWS + 1));
    assert_eq!(segments[2], Segment::Chunks { from: 2, to: 2 });
    assert_eq!(expanded, after);
}

#[test]
fn a_row_removed_from_a_chunk_resends_that_chunk_alone() {
    let before = names(CHUNK_ROWS * 3);
    let mut after = before.clone();
    after.remove(CHUNK_ROWS * 2 + 10);
    let (segments, expanded) = round_trip(&before, &after);
    let segments = segments.expect("a change");
    assert_eq!(segments[0], Segment::Chunks { from: 0, to: 1 });
    assert!(matches!(&segments[1], Segment::Ids(ids) if ids.len() == CHUNK_ROWS - 1));
    assert_eq!(expanded, after);
}

#[test]
fn a_whole_chunk_that_moved_is_named_in_its_new_place() {
    let before = names(CHUNK_ROWS * 3);
    let mut after: Vec<String> = before[..CHUNK_ROWS].to_vec();
    after.extend_from_slice(&before[CHUNK_ROWS * 2..]);
    after.extend_from_slice(&before[CHUNK_ROWS..CHUNK_ROWS * 2]);
    let (segments, expanded) = round_trip(&before, &after);
    assert_eq!(
        segments,
        Some(vec![
            Segment::Chunks { from: 0, to: 0 },
            Segment::Chunks { from: 2, to: 2 },
            Segment::Chunks { from: 1, to: 1 },
        ])
    );
    assert_eq!(expanded, after);
}

#[test]
fn a_chunk_is_kept_only_when_its_ids_hash_matches() {
    let prefix = names(CHUNK_ROWS);
    let mut chunks = chunks_of(&refs(&prefix));
    // Right ends and length, wrong rows between them (two swapped inside).
    let mut swapped = prefix.clone();
    swapped.swap(5, 6);
    chunks[0].hash = ids_hash(refs(&swapped));
    assert!(matches!(
        segments(&chunks, &refs(&prefix)).as_deref(),
        Some([Segment::Ids(ids)]) if ids.len() == CHUNK_ROWS
    ));
}

#[test]
fn a_chunk_is_kept_only_when_its_ends_are_its_length_apart() {
    let prefix = names(CHUNK_ROWS);
    let mut chunks = chunks_of(&refs(&prefix));
    chunks[0].rows = CHUNK_ROWS - 1;
    assert!(segments(&chunks, &refs(&prefix)).is_some_and(|segments| {
        !segments.iter().any(|segment| matches!(segment, Segment::Chunks { .. }))
    }));
}

#[test]
fn a_prefix_that_lost_its_last_chunk_says_so() {
    let before = names(CHUNK_ROWS * 2);
    let after = before[..CHUNK_ROWS].to_vec();
    let (segments, expanded) = round_trip(&before, &after);
    assert_eq!(segments, Some(vec![Segment::Chunks { from: 0, to: 0 }]));
    assert_eq!(expanded, after);
    let (segments, expanded) = round_trip(&before, &[]);
    assert_eq!(segments, Some(Vec::new()));
    assert!(expanded.is_empty());
}

#[test]
fn bodies_fit_the_budget_and_the_rest_are_stale() {
    // Three band rows of 100, 300 and 50 bytes in a 200-byte budget: the 300 is stale, and the
    // smaller one after it still goes.
    let fit = fit_bodies(&[(100, false), (300, false), (50, false)], 200);
    assert_eq!(fit, Fit { send: vec![0, 2], stale: vec![1], page: 0 });
}

#[test]
fn the_first_body_always_goes() {
    let fit = fit_bodies(&[(500, false), (10, false)], 200);
    assert_eq!(fit.send, vec![0]);
    assert_eq!(fit.stale, vec![1]);
    let fit = fit_bodies(&[(500, true), (10, true)], 200);
    assert_eq!(fit, Fit { send: vec![0], stale: Vec::new(), page: 1 });
}

#[test]
fn a_page_stops_at_the_first_row_that_does_not_fit() {
    // Page rows are never stale: the page ends, and the next page reads the rest in order.
    let fit = fit_bodies(&[(50, false), (100, true), (100, true), (10, true)], 200);
    assert_eq!(fit, Fit { send: vec![0, 1], stale: Vec::new(), page: 1 });
}

/// A tiny deterministic generator, so the model tests need no crate.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }
}

/// The list the model changes: ids in order (real workspace ids, `ws_` and 32 hex), each with a
/// content version, and the sticky ones.
struct List {
    order: Vec<String>,
    version: HashMap<String, u64>,
    sticky: HashSet<String>,
    next_id: u64,
    /// Each body's size in bytes.
    body: usize,
}

impl List {
    fn new(rows: usize, body: usize) -> Self {
        let mut list = Self {
            order: Vec::new(),
            version: HashMap::new(),
            sticky: HashSet::new(),
            next_id: 0,
            body,
        };
        for _ in 0..rows {
            let id = list.fresh();
            list.order.push(id);
        }
        list
    }

    fn fresh(&mut self) -> String {
        self.next_id += 1;
        let id = format!("ws_{:032x}", self.next_id.wrapping_mul(0x9e37_79b9_7f4a_7c15));
        self.version.insert(id.clone(), 0);
        id
    }

    fn build(&self, id: &str) -> Vec<u8> {
        let mut bytes =
            format!("{id}:{}", self.version.get(id).copied().unwrap_or_default()).into_bytes();
        bytes.resize(self.body.max(bytes.len()), b' ');
        bytes
    }

    fn digest_of(&self, id: &str) -> u64 {
        digest(&self.build(id))
    }

    /// The sticky rows' places, in list order, capped.
    fn sticky_places(&self) -> Vec<usize> {
        self.order
            .iter()
            .enumerate()
            .filter(|(_, id)| self.sticky.contains(*id))
            .map(|(at, _)| at)
            .take(MAX_STICKY)
            .collect()
    }

    fn sticky_ids(&self) -> Vec<String> {
        self.sticky_places().into_iter().map(|at| self.order[at].clone()).collect()
    }

    /// One random change: an arrival (at the top, in the middle or at the end), a removal, a move,
    /// an edit, or a row becoming or ending sticky.
    fn change(&mut self, rng: &mut Rng) {
        let len = self.order.len();
        match rng.below(8) {
            0 => {
                let id = self.fresh();
                self.order.insert(0, id);
            }
            1 => {
                let id = self.fresh();
                let at = rng.below(len + 1);
                self.order.insert(at, id);
            }
            2 => {
                let id = self.fresh();
                self.order.push(id);
            }
            3 if len > 1 => {
                let id = self.order.remove(rng.below(len));
                self.sticky.remove(&id);
            }
            4 if len > 1 => {
                let id = self.order.remove(rng.below(len));
                let at = rng.below(len);
                self.order.insert(at, id);
            }
            5 | 6 if len > 0 => {
                if let Some(id) = self.order.get(rng.below(len)) {
                    *self.version.entry(id.clone()).or_default() += 1;
                }
            }
            _ if len > 0 => {
                if let Some(id) = self.order.get(rng.below(len)).cloned()
                    && !self.sticky.remove(&id)
                {
                    self.sticky.insert(id);
                }
            }
            _ => {}
        }
    }
}

/// The client: its prefix's ids, the bodies it keeps (id to the digest of the body it holds), its
/// sticky ids, and the reply fields it sends back.
#[derive(Default)]
struct Client {
    prefix: Vec<String>,
    bodies: HashMap<String, u64>,
    sticky: Vec<String>,
    sticky_digest: Option<u64>,
    count: usize,
    anchor: Option<String>,
    complete: bool,
    total: Option<usize>,
}

/// What one read asked and got, for the invariants.
struct Read {
    listed: Vec<String>,
    stale: HashSet<String>,
    request_bytes: usize,
    keep: Keep,
    built: usize,
}

/// About what a request costs on the wire: 4 + 2 ids + 16 hex a chunk, the id and 20 a row.
fn request_bytes(chunks: &[Chunk], rows: &[(String, Option<u64>)]) -> usize {
    chunks.iter().map(|chunk| chunk.first.len() + chunk.last.len() + 32).sum::<usize>()
        + rows.iter().map(|(id, _)| id.len() + 24).sum::<usize>()
}

/// `client` reads `limit` more rows with its reader's top row at prefix place `focus` and `band`
/// rows each side checked: the request a client sends, [`compose`]'s reply, applied as a client
/// applies it.
fn read(list: &List, client: &mut Client, limit: usize, focus: usize, band: usize) -> Read {
    let chunks = chunks_of(&refs(&client.prefix));
    let focus = focus.min(client.prefix.len().saturating_sub(1));
    let low = focus.saturating_sub(band);
    let high = (focus + band + 1).min(client.prefix.len());
    let mut listed: Vec<(String, Option<u64>)> = Vec::new();
    let mut seen = HashSet::new();
    for id in client.sticky.iter().chain(&client.prefix[low..high]) {
        if seen.insert(id.clone()) {
            listed.push((id.clone(), client.bodies.get(id).copied()));
        }
    }
    let keep = Keep {
        focus: client.prefix.get(focus).cloned(),
        through: high.checked_sub(1).and_then(|last| client.prefix.get(last).cloned()),
        below: high.saturating_sub(focus + 1),
    };
    let held = Held {
        count: client.count,
        anchor: client.anchor.clone(),
        complete: client.complete,
        total: client.total,
    };
    let order = refs(&list.order);
    let sticky = list.sticky_places();
    let sticky_digest = ids_hash(sticky.iter().map(|at| order[*at]));
    let listing = Listing {
        order: &order,
        sticky: &sticky,
        needed: &[],
        keyed_end: None,
        sticky_digest,
        groups_digest: 0,
    };
    let ask = Ask {
        limit,
        held: &held,
        keep: Some(&keep),
        chunks: &chunks,
        rows: &listed,
        sticky_digest: client.sticky_digest,
        groups_digest: Some(0),
    };
    let reply = compose(&listing, &ask, |_| false, |at| list.build(order[at]));
    // The client applies it.
    let held_chunks: Vec<Vec<String>> =
        client.prefix.chunks(CHUNK_ROWS).map(<[String]>::to_vec).collect();
    client.prefix = expand(&held_chunks, reply.segments.as_deref());
    for body in &reply.bodies {
        client.bodies.insert(list.order[body.at].clone(), body.digest);
    }
    for (id, _) in &reply.left {
        client.bodies.remove(id);
    }
    if reply.sticky_changed {
        client.sticky = list.sticky_ids();
        client.sticky_digest = Some(sticky_digest);
    }
    let window: HashSet<&String> = client.prefix.iter().chain(&client.sticky).collect();
    client.bodies.retain(|id, _| window.contains(id));
    client.count = reply.count;
    client.anchor = client.prefix.last().cloned();
    client.complete = reply.count == reply.total;
    client.total = Some(reply.total);
    Read {
        listed: listed.into_iter().map(|(id, _)| id).collect(),
        stale: reply.stale.iter().map(|at| list.order[*at].clone()).collect(),
        request_bytes: request_bytes(&chunks, &[])
            + seen.iter().map(|id| id.len() + 24).sum::<usize>(),
        keep,
        built: reply.built,
    }
}

/// After every reply: the prefix is exactly the list's first `count` ids with none twice; every
/// sticky row is held; every listed row still in the window, and every sticky row, has a current
/// body unless the reply left it stale; and the reader's rows are all still in the prefix.
fn check(list: &List, client: &Client, read: &Read, step: usize) {
    assert_eq!(
        client.prefix,
        list.order[..client.count].to_vec(),
        "step {step}: the prefix is not the list's first {} rows",
        client.count
    );
    let unique: HashSet<&String> = client.prefix.iter().collect();
    assert_eq!(unique.len(), client.prefix.len(), "step {step}: a row is held twice");
    assert_eq!(client.sticky, list.sticky_ids(), "step {step}: the sticky rows are not held");
    let prefix: HashSet<&String> = client.prefix.iter().collect();
    for id in read.listed.iter().chain(&client.sticky) {
        let in_window = prefix.contains(id) || client.sticky.contains(id);
        if !in_window || read.stale.contains(id) {
            continue;
        }
        assert_eq!(
            client.bodies.get(id),
            Some(&list.digest_of(id)),
            "step {step}: the body of {id} is not current"
        );
    }
    let at = |id: &Option<String>| {
        id.as_ref().and_then(|id| list.order.iter().position(|row| row == id))
    };
    if let Some(through) = at(&read.keep.through) {
        assert!(client.count > through, "step {step}: the reader's rows left");
    } else if let Some(focus) = at(&read.keep.focus) {
        let floor = (focus + 1 + read.keep.below).min(list.order.len());
        assert!(client.count >= floor, "step {step}: the reader's rows left");
    }
}

/// Pages under churn never duplicate or miss a row, the bodies the
/// client checks stay current, and the reader's rows stay; with big bodies some go stale and come
/// back on the next read.
#[test]
fn model_pages_under_churn_hold_exactly_the_window() {
    for seed in 1..=24_u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        // Some seeds with 8 KiB bodies, so a reply's 256 KiB holds 32 and pages stop early.
        let body = if seed % 3 == 0 { 8 * 1024 } else { 100 };
        let mut list = List::new(30 + rng.below(400), body);
        let mut client = Client::default();
        for step in 0..200 {
            for _ in 0..rng.below(6) {
                list.change(&mut rng);
            }
            let limit = if rng.below(3) == 0 { 1 + rng.below(60) } else { 0 };
            let focus = rng.below(client.prefix.len().max(1));
            let band = 1 + rng.below(40);
            let first = read(&list, &mut client, limit, focus, band);
            check(&list, &client, &first, step);
            if !first.stale.is_empty() {
                // A stale body comes back on the next read with nothing changed in between.
                let again = read(&list, &mut client, 0, focus, band);
                check(&list, &client, &again, step);
            }
        }
    }
}

/// 4,096 workspaces (the daemon's most) walk once, in order, and the deepest request
/// stays small (chunks are O(depth / 64)); a quiet check then is unchanged and builds
/// only the rows it lists.
#[test]
fn model_walks_the_most_workspaces_with_a_small_request() {
    let list = List::new(4_096, 2_000);
    let mut client = Client::default();
    let mut largest = 0;
    let mut pages = 0;
    while !client.complete || client.prefix.is_empty() {
        let focus = client.prefix.len().saturating_sub(1);
        let read = read(&list, &mut client, 200, focus, 100);
        check(&list, &client, &read, pages);
        largest = largest.max(read.request_bytes);
        pages += 1;
        assert!(pages < 100, "the walk does not end");
    }
    assert_eq!(client.prefix, list.order);
    // 64 chunks of real ids and a 200-row band: well under 24 KiB.
    assert!(largest <= 24 * 1024, "the deepest request took {largest} bytes");
    let before = client.bodies.clone();
    let quiet = read(&list, &mut client, 0, 2_000, 100);
    assert!(quiet.stale.is_empty());
    assert_eq!(client.bodies, before);
    assert_eq!(quiet.built, quiet.listed.len());
}

/// Bursts of 65 to 500 rows above the reader: nothing on screen or in the
/// read-ahead leaves, the rows that arrived come as ids, and only the rows near the reader that
/// entered get bodies.
#[test]
fn model_bursts_above_the_reader_take_nothing_away() {
    for burst in [65, 128, 250, 500] {
        let mut list = List::new(1_000, 300);
        let mut client = Client::default();
        while client.count < 600 {
            let focus = client.prefix.len().saturating_sub(1);
            let read = read(&list, &mut client, 200, focus, 50);
            check(&list, &client, &read, 0);
        }
        // The reader's top row is 300 deep; it reads 100 rows each side.
        let focus_id = client.prefix[300].clone();
        let through_id = client.prefix[400].clone();
        for _ in 0..burst {
            let id = list.fresh();
            list.order.insert(0, id);
        }
        let read = read(&list, &mut client, 0, 300, 100);
        check(&list, &client, &read, burst);
        let through = list.order.iter().position(|id| *id == through_id).unwrap_or_default();
        assert!(client.count > through, "burst {burst}: the read-ahead left");
        let focus = client.prefix.iter().position(|id| *id == focus_id);
        assert_eq!(focus, Some(300 + burst), "burst {burst}: the reader's row moved");
        // Rows built: the listed band (at most 201), and arrivals the band reaches (none: the
        // burst is far above the reader's band).
        assert!(read.built <= 201, "burst {burst}: built {}", read.built);
    }
}
