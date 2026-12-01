//! The held prefix as chunks and the body budget (`list_window.rs`, design revision 2, H4 and H5):
//! std only. Each rule has a test that fails without it; `model_*` runs a chunked client against a
//! list that changes between and during its pages and checks after every reply that its prefix is
//! exactly the list's first `count` ids, its sticky rows are all held, and every body it keeps near
//! the reader is current unless the reply named it stale.

use std::collections::{HashMap, HashSet};

use super::tests::{List, Rng, refs};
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

/// The chunked client: the prefix's ids, the bodies it keeps (id → the digest of the body), the
/// sticky rows, and the reply fields it keeps.
#[derive(Default)]
struct Client {
    prefix: Vec<String>,
    bodies: HashMap<String, u64>,
    sticky: Vec<String>,
    count: usize,
    anchor: Option<String>,
    complete: bool,
}

/// What one read did, for the invariant: the bodies left stale, and the request's size.
struct Read {
    stale: HashSet<String>,
    request_bytes: usize,
    band: Vec<String>,
}

/// About what a request costs on the wire: 40 bytes a chunk, 30 plus the id a body row.
fn request_bytes(chunks: &[Chunk], rows: &[(String, Option<u64>)]) -> usize {
    chunks.len() * 40 + rows.iter().map(|(id, _)| id.len() + 30).sum::<usize>()
}

/// The daemon's answer (what `list_workspaces_window` does, on ids alone) to `client` reading
/// `limit` more rows with its reader at prefix place `focus` and `band` rows around it, applied to
/// the client. Every body is `body` bytes; the budget is `budget`.
fn read(
    list: &List,
    client: &mut Client,
    limit: usize,
    focus: usize,
    band: usize,
    body: usize,
    budget: usize,
) -> Read {
    // The request: the chunks, and body rows for the sticky rows and the band.
    let chunks = chunks_of(&refs(&client.prefix));
    let band_ids: Vec<String> =
        client.prefix.iter().skip(focus.saturating_sub(band)).take(band * 2 + 1).cloned().collect();
    let mut listed: Vec<(String, Option<u64>)> = Vec::new();
    for id in client.sticky.iter().chain(&band_ids) {
        if !listed.iter().any(|(held, _)| held == id) {
            listed.push((id.clone(), client.bodies.get(id).copied()));
        }
    }
    let request_bytes = request_bytes(&chunks, &listed);
    // The daemon: the prefix the client keeps, then the page.
    let order = refs(&list.order);
    let held = Held {
        rows: Vec::new(),
        count: client.count,
        anchor: client.anchor.clone(),
        complete: client.complete,
    };
    let base = kept_prefix(&order, &held, growth(limit));
    let end = (base + limit).min(order.len()).min(MAX_HELD);
    let sticky: Vec<String> =
        list.order.iter().filter(|id| list.sticky.contains(*id)).cloned().collect();
    // Bodies wanted, in priority: sticky rows not listed or changed, listed rows that changed,
    // band rows a changed chunk brought, then the page.
    let in_window: HashSet<&str> =
        order.iter().take(end).copied().chain(sticky.iter().map(String::as_str)).collect();
    let listed_digest: HashMap<&str, Option<u64>> =
        listed.iter().map(|(id, digest)| (id.as_str(), *digest)).collect();
    let mut wanted: Vec<(String, bool)> = Vec::new();
    let push = |id: &str, page: bool, wanted: &mut Vec<(String, bool)>| {
        if !wanted.iter().any(|(held, _)| held == id) {
            wanted.push((id.to_owned(), page));
        }
    };
    for id in &sticky {
        if listed_digest.get(id.as_str()).copied().flatten() != Some(list.digest_of(id)) {
            push(id, false, &mut wanted);
        }
    }
    for (id, digest) in &listed {
        if in_window.contains(id.as_str()) && *digest != Some(list.digest_of(id)) {
            push(id, false, &mut wanted);
        }
    }
    // The band in the new prefix: the rows around the place the focus row now has.
    let focus_id = client.prefix.get(focus).cloned();
    let new_focus = focus_id
        .and_then(|id| order.iter().take(base).position(|row| *row == id))
        .unwrap_or(focus.min(base));
    for id in order.iter().take(base).skip(new_focus.saturating_sub(band)).take(band * 2 + 1) {
        if listed_digest.get(id).copied().flatten() != Some(list.digest_of(id)) {
            push(id, false, &mut wanted);
        }
    }
    for id in order.iter().take(end).skip(base) {
        push(id, true, &mut wanted);
    }
    let fit = fit_bodies(&wanted.iter().map(|(_, page)| (body, *page)).collect::<Vec<_>>(), budget);
    // The page is the rows from `base` up to the first page row whose body did not go (a sticky row
    // there carries its body as a sticky row).
    let sent: HashSet<usize> = fit.send.iter().copied().collect();
    let page_at: HashMap<&str, usize> = wanted
        .iter()
        .enumerate()
        .filter(|(_, (_, page))| *page)
        .map(|(at, (id, _))| (id.as_str(), at))
        .collect();
    let prefix_end = base
        + order[base..end]
            .iter()
            .take_while(|id| page_at.get(*id).is_none_or(|at| sent.contains(at)))
            .count();
    let new_prefix: Vec<&str> = order.iter().take(prefix_end).copied().collect();
    let segments = segments(&chunks, &new_prefix);
    // The client applies the reply.
    let held_chunks = held_chunks(&client.prefix);
    client.prefix = expand(&held_chunks, segments.as_deref());
    client.sticky = sticky;
    for at in &fit.send {
        let id = &wanted[*at].0;
        client.bodies.insert(id.clone(), list.digest_of(id));
    }
    let kept: HashSet<&String> = client.prefix.iter().chain(&client.sticky).collect();
    client.bodies.retain(|id, _| kept.contains(id));
    client.count = prefix_end;
    client.anchor = prefix_end.checked_sub(1).map(|last| list.order[last].clone());
    client.complete = prefix_end == list.order.len();
    let stale = fit.stale.iter().map(|at| wanted[*at].0.clone()).collect();
    let band =
        order.iter().take(prefix_end).skip(new_focus.saturating_sub(band)).take(band * 2 + 1);
    Read { stale, request_bytes, band: band.map(|id| (*id).to_owned()).collect() }
}

/// After every reply: the prefix is exactly the list's first `count` ids with none twice, every
/// sticky row is held, and every sticky or band body is current unless the reply left it stale.
fn check(list: &List, client: &Client, read: &Read, step: usize) {
    assert_eq!(
        client.prefix,
        list.order[..client.count].to_vec(),
        "step {step}: the prefix is not the list's first {} rows",
        client.count
    );
    let unique: HashSet<&String> = client.prefix.iter().collect();
    assert_eq!(unique.len(), client.prefix.len(), "step {step}: a row is held twice");
    for id in &list.sticky {
        assert!(client.sticky.contains(id), "step {step}: sticky {id} is not held");
    }
    for id in client.sticky.iter().chain(&read.band) {
        if read.stale.contains(id) {
            continue;
        }
        assert_eq!(
            client.bodies.get(id),
            Some(&list.digest_of(id)),
            "step {step}: the body of {id} is not current"
        );
    }
}

/// WS-PAGE-4 and WS-PAGE-10 with chunks: pages under churn never duplicate or miss a row, and the
/// bodies near the reader stay current.
#[test]
fn model_chunked_pages_under_churn_hold_exactly_the_prefix() {
    for seed in 1..=24_u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let mut list = List::new(30 + rng.below(400));
        let mut client = Client::default();
        for step in 0..250 {
            for _ in 0..rng.below(6) {
                list.change(&mut rng);
            }
            let limit = if rng.below(3) == 0 { 1 + rng.below(60) } else { 0 };
            let focus = rng.below(client.prefix.len().max(1));
            // A small budget some of the time, so bodies go stale and pages stop early.
            let budget = if rng.below(4) == 0 { 400 } else { WINDOW_ROW_BYTES };
            let read = read(&list, &mut client, limit, focus, 8, 100, budget);
            check(&list, &client, &read, step);
            // A stale body comes back on the next read with nothing changed in between.
            if !read.stale.is_empty() {
                let again = super::tests::refs(&client.prefix).len();
                let next =
                    self::read(&list, &mut client, 0, focus.min(again), 8, 100, WINDOW_ROW_BYTES);
                check(&list, &client, &next, step);
            }
        }
    }
}

/// WS-PAGE-3 without a cap: 5,000 rows walk once, in order, and the request stays small at the
/// bottom (WS-PAGE-21: the chunks are O(depth / 64)).
#[test]
fn model_walks_five_thousand_rows_with_a_small_request() {
    let list = List::new(5_000);
    let mut client = Client::default();
    let mut largest = 0;
    let mut pages = 0;
    while !client.complete || client.prefix.is_empty() {
        let focus = client.prefix.len().saturating_sub(1);
        let read = read(&list, &mut client, 200, focus, 100, 2_000, WINDOW_ROW_BYTES);
        check(&list, &client, &read, pages);
        largest = largest.max(read.request_bytes);
        pages += 1;
        assert!(pages < 100, "the walk does not end");
    }
    assert_eq!(client.prefix, list.order);
    assert!(largest <= 16 * 1024, "the deepest request took {largest} bytes");
}

/// A quiet list answers no segments and no bodies on a refresh.
#[test]
fn model_a_quiet_refresh_sends_nothing() {
    let list = List::new(300);
    let mut client = Client::default();
    read(&list, &mut client, 200, 0, 8, 100, WINDOW_ROW_BYTES);
    let chunks = chunks_of(&refs(&client.prefix));
    assert_eq!(segments(&chunks, &refs(&list.order[..client.count])), None);
    let before = client.bodies.clone();
    let read = read(&list, &mut client, 0, 100, 8, 100, WINDOW_ROW_BYTES);
    assert!(read.stale.is_empty());
    assert_eq!(client.bodies, before);
}
