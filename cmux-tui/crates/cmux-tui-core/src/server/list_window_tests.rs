//! The window rules on their own (`list_window.rs`): std only, so `rustc --test` runs them without
//! the daemon. Each rule has a test that fails without it; `model_*` runs a client against a list
//! that changes between and during its pages and checks, after every reply, that it holds exactly
//! the window: no row twice, none missing, every digest current.

use super::*;

fn ids(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

pub(super) fn refs(order: &[String]) -> Vec<&str> {
    order.iter().map(String::as_str).collect()
}

fn held(rows: &[&str], count: usize, anchor: Option<&str>, complete: bool) -> Held {
    Held {
        rows: rows.iter().map(|id| ((*id).to_owned(), Some(1))).collect(),
        count,
        anchor: anchor.map(str::to_owned),
        complete,
    }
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
    for bad in ["", "xyz", "00000000000000000", "-1"] {
        assert_eq!(parse_digest(bad), None, "{bad:?}");
    }
}

#[test]
fn nothing_held_keeps_nothing() {
    let order = ids("a b c");
    assert_eq!(kept_prefix(&refs(&order), &Held::default(), 64), 0);
}

#[test]
fn the_prefix_keeps_its_count() {
    let order = ids("a b c d e");
    assert_eq!(kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), false), 64), 3);
}

/// Rule: arrivals above the anchor grow the prefix through the anchor, so the rows the client
/// holds stay held (the window never drops a row under the reader for a row added at the top).
#[test]
fn arrivals_above_the_anchor_keep_the_anchor() {
    let order = ids("n1 n2 a b c d e");
    let kept = kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), false), 64);
    assert_eq!(kept, 5, "the prefix reaches c again");
}

/// Rule: the growth is bounded; past it the anchor goes and the bottom rows leave.
#[test]
fn a_burst_past_the_growth_lets_the_bottom_rows_go() {
    let mut order: Vec<String> = (0..10).map(|n| format!("n{n}")).collect();
    order.extend(ids("a b c"));
    let kept = kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), false), 4);
    assert_eq!(kept, 3, "a burst of 10 over a growth of 4 keeps only the count");
    assert_eq!(growth(10), MIN_GROWTH);
    assert_eq!(growth(500), 500);
}

/// Rule: rows that leave above the anchor are replaced from below (the count is kept), so the
/// window does not shrink and no reload is needed to fill it.
#[test]
fn removals_above_keep_the_count() {
    let order = ids("b c d e");
    let kept = kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), false), 64);
    assert_eq!(kept, 3, "d enters at the bottom edge");
}

/// The anchor itself gone or moved far down: the count stands.
#[test]
fn an_anchor_that_left_or_moved_far_keeps_the_count() {
    let order = ids("a b d e f");
    assert_eq!(kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), false), 64), 3);
    let mut far: Vec<String> = ids("a b d");
    far.extend((0..100).map(|n| format!("x{n}")));
    far.push("c".into());
    assert_eq!(kept_prefix(&refs(&far), &held(&["a", "b", "c"], 3, Some("c"), false), 64), 3);
}

/// Rule: a client that held the whole list holds the new last row too.
#[test]
fn a_complete_list_stays_complete() {
    let order = ids("a b c d");
    let kept = kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), true), 64);
    assert_eq!(kept, 4);
    // Not complete: the new last row waits for its page.
    let kept = kept_prefix(&refs(&order), &held(&["a", "b", "c"], 3, Some("c"), false), 64);
    assert_eq!(kept, 3);
}

#[test]
fn a_complete_list_grows_by_at_most_the_growth() {
    let order: Vec<String> = (0..50).map(|n| format!("r{n}")).collect();
    let kept = kept_prefix(&refs(&order), &held(&["r0", "r1"], 2, Some("r1"), true), 8);
    assert_eq!(kept, 10);
}

#[test]
fn the_prefix_never_passes_the_list_or_the_held_bound() {
    let order = ids("a b");
    assert_eq!(kept_prefix(&refs(&order), &held(&["a", "b", "c"], 9, None, false), 64), 2);
    let long: Vec<String> = (0..MAX_HELD + 10).map(|n| format!("r{n}")).collect();
    let h = Held { count: MAX_HELD + 5, ..Held::default() };
    assert_eq!(kept_prefix(&refs(&long), &h, 64), MAX_HELD);
}

/// Rule: a keyed prefix (the notification ledger, newest first) reaches every row at or before
/// the anchor's key, also when the anchor's row is gone.
#[test]
fn a_keyed_prefix_is_bounded_by_its_anchor_key() {
    // Keys as (Reverse(time), id) are ascending in display order; here plain integers stand in.
    let order = [1, 2, 3, 5, 8, 13];
    assert_eq!(kept_keyed_prefix(&order, None), 0);
    assert_eq!(kept_keyed_prefix(&order, Some(&5)), 4);
    // The anchor's row (4) was cleared: the rows before it stay, no more.
    assert_eq!(kept_keyed_prefix(&order, Some(&4)), 3);
    // New rows at the top (keys below 1) join the prefix without moving its end.
    let grown = [0, 1, 2, 3, 5, 8, 13];
    assert_eq!(kept_keyed_prefix(&grown, Some(&5)), 5);
}

/// Sticky rows past the prefix follow it in list order, once each.
#[test]
fn sticky_rows_join_the_window_once_in_order() {
    assert_eq!(window_places(3, &[9, 1, 5, 9]), vec![0, 1, 2, 5, 9]);
    assert_eq!(window_places(0, &[]), Vec::<usize>::new());
}

fn row(id: &str, digest: u64) -> (String, u64) {
    (id.to_owned(), digest)
}

fn have(id: &str, digest: u64) -> (String, Option<u64>) {
    (id.to_owned(), Some(digest))
}

/// Rule: a held row is sent again only when its digest moved; an unchanged window sends nothing.
#[test]
fn only_changed_or_new_rows_are_sent() {
    let held = [have("a", 1), have("b", 2)];
    let window = [row("a", 1), row("b", 3), row("c", 4)];
    let diff = diff(&held, &window);
    assert_eq!(diff.send, vec![1, 2]);
    assert!(diff.left.is_empty());
    assert_eq!(diff.order, None, "c follows the held rows");
    let same = super::diff(&held, &[row("a", 1), row("b", 2)]);
    assert_eq!(same, Diff::default());
}

/// A held row the client has no digest for (it sent none, or one it could not read) is sent.
#[test]
fn a_held_row_with_no_digest_is_sent() {
    let held = [("a".to_owned(), None)];
    assert_eq!(diff(&held, &[row("a", 1)]).send, vec![0]);
}

#[test]
fn rows_that_leave_are_named() {
    let held = [have("a", 1), have("b", 2), have("c", 3)];
    let diff = diff(&held, &[row("a", 1), row("c", 3)]);
    assert_eq!(diff.left, vec!["b".to_owned()]);
    assert_eq!(diff.order, None);
}

/// Rule: `order` goes exactly when the client could not infer it: a row that moved, or a new row
/// that is not after every held row.
#[test]
fn order_goes_only_when_it_cannot_be_inferred() {
    let held = [have("a", 1), have("b", 2)];
    let moved = diff(&held, &[row("b", 2), row("a", 1)]);
    assert_eq!(moved.order, Some(ids("b a")));
    let new_at_top = diff(&held, &[row("n", 9), row("a", 1), row("b", 2)]);
    assert_eq!(new_at_top.order, Some(ids("n a b")));
    let appended = diff(&held, &[row("a", 1), row("b", 2), row("n", 9)]);
    assert_eq!(appended.order, None);
}

#[test]
fn applying_a_reply_gives_the_window() {
    let held = vec![have("a", 1), have("b", 2), have("c", 3)];
    let window = vec![row("n", 9), row("a", 1), row("c", 4)];
    let diff = diff(&held, &window);
    let sent: Vec<(String, u64)> =
        diff.send.iter().filter_map(|at| window.get(*at).cloned()).collect();
    let next = apply(&held, &sent, &diff.left, diff.order.as_deref());
    let expected: Vec<(String, Option<u64>)> =
        window.iter().map(|(id, digest)| (id.clone(), Some(*digest))).collect();
    assert_eq!(next, expected);
}

/// A tiny deterministic generator, so the model tests need no crate.
pub(super) struct Rng(pub(super) u64);

impl Rng {
    pub(super) fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    pub(super) fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }
}

/// The list the model changes: ids in order, each with a content version.
pub(super) struct List {
    pub(super) order: Vec<String>,
    pub(super) version: HashMap<String, u64>,
    pub(super) sticky: HashSet<String>,
    next_id: usize,
}

impl List {
    pub(super) fn new(rows: usize) -> Self {
        let mut list =
            Self { order: Vec::new(), version: HashMap::new(), sticky: HashSet::new(), next_id: 0 };
        for _ in 0..rows {
            let id = list.fresh();
            list.order.push(id);
        }
        list
    }

    fn fresh(&mut self) -> String {
        self.next_id += 1;
        let id = format!("w{}", self.next_id);
        self.version.insert(id.clone(), 0);
        id
    }

    pub(super) fn digest_of(&self, id: &str) -> u64 {
        let version = self.version.get(id).copied().unwrap_or_default();
        digest(format!("{id}:{version}").as_bytes())
    }

    /// One random change: an arrival (at the top, in the middle or at the end), a removal, a move,
    /// an edit, or a row becoming or ending sticky.
    pub(super) fn change(&mut self, rng: &mut Rng) {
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

/// The client: what it holds and the reply fields it keeps.
#[derive(Default)]
struct Client {
    rows: Vec<(String, Option<u64>)>,
    count: usize,
    anchor: Option<String>,
    complete: bool,
}

/// The daemon's answer to `client` asking for `limit` more rows of `list` (what
/// `list_workspaces_window` does, on ids alone), applied to the client. Returns the window the
/// daemon picked, as `(id, digest)`, for the invariant.
fn read(list: &List, client: &mut Client, limit: usize) -> Vec<(String, u64)> {
    let order = refs(&list.order);
    let held = Held {
        rows: client.rows.clone(),
        count: client.count,
        anchor: client.anchor.clone(),
        complete: client.complete,
    };
    let base = kept_prefix(&order, &held, growth(limit));
    let prefix = (base + limit).min(order.len()).min(MAX_HELD);
    let sticky: Vec<usize> = order
        .iter()
        .enumerate()
        .filter(|(_, id)| list.sticky.contains(**id))
        .map(|(at, _)| at)
        .collect();
    let window: Vec<(String, u64)> = window_places(prefix, &sticky)
        .into_iter()
        .filter_map(|at| order.get(at))
        .map(|id| ((*id).to_owned(), list.digest_of(id)))
        .collect();
    let diff = diff(&client.rows, &window);
    let sent: Vec<(String, u64)> =
        diff.send.iter().filter_map(|at| window.get(*at).cloned()).collect();
    client.rows = apply(&client.rows, &sent, &diff.left, diff.order.as_deref());
    client.count = prefix;
    client.anchor =
        prefix.checked_sub(1).and_then(|last| order.get(last)).map(|id| (*id).to_owned());
    client.complete = prefix == order.len();
    window
}

/// The invariant after every reply: the client holds exactly the window, in order, every digest
/// current, no id twice; the window is the first `count` rows of the list plus its sticky rows.
fn check(list: &List, client: &Client, window: &[(String, u64)], step: usize) {
    let expected: Vec<(String, Option<u64>)> =
        window.iter().map(|(id, digest)| (id.clone(), Some(*digest))).collect();
    assert_eq!(client.rows, expected, "step {step}: the client does not hold the window");
    let unique: HashSet<&str> = client.rows.iter().map(|(id, _)| id.as_str()).collect();
    assert_eq!(unique.len(), client.rows.len(), "step {step}: a row is held twice");
    for (at, id) in list.order.iter().take(client.count).enumerate() {
        assert_eq!(
            client.rows.get(at).map(|(held, _)| held.as_str()),
            Some(id.as_str()),
            "step {step}: the prefix has a gap at {at}"
        );
    }
    for id in &list.sticky {
        assert!(unique.contains(id.as_str()), "step {step}: sticky {id} is not held");
    }
}

/// WS-PAGE-4: pages under churn, between and during the reads, never duplicate or miss a row.
#[test]
fn model_pages_under_churn_hold_exactly_the_window() {
    for seed in 1..=24_u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let mut list = List::new(30 + rng.below(200));
        let mut client = Client::default();
        for step in 0..250 {
            for _ in 0..rng.below(6) {
                list.change(&mut rng);
            }
            // Read a page sometimes, else refresh what is held (`limit: 0`).
            let limit = if rng.below(3) == 0 { 1 + rng.below(40) } else { 0 };
            let window = read(&list, &mut client, limit);
            check(&list, &client, &window, step);
        }
    }
}

/// Walking pages with no change reads every row once, in order, and ends with the whole list.
#[test]
fn model_walks_every_row_once() {
    let list = List::new(97);
    let mut client = Client::default();
    let mut pages = 0;
    while !client.complete || client.rows.is_empty() {
        let window = read(&list, &mut client, 10);
        check(&list, &client, &window, pages);
        pages += 1;
        assert!(pages < 20, "the walk does not end");
    }
    assert_eq!(pages, 10);
    let held: Vec<&str> = client.rows.iter().map(|(id, _)| id.as_str()).collect();
    assert_eq!(held, refs(&list.order));
}

/// Only rows that changed come back: a quiet list answers nothing on a refresh.
#[test]
fn model_a_quiet_refresh_sends_nothing() {
    let mut list = List::new(50);
    let mut client = Client::default();
    read(&list, &mut client, 20);
    let order = refs(&list.order);
    let held = Held {
        rows: client.rows.clone(),
        count: client.count,
        anchor: client.anchor.clone(),
        complete: client.complete,
    };
    let base = kept_prefix(&order, &held, growth(0));
    let window: Vec<(String, u64)> =
        order.iter().take(base).map(|id| ((*id).to_owned(), list.digest_of(id))).collect();
    assert_eq!(diff(&client.rows, &window), Diff::default());
    // One edit inside the window: only that row.
    if let Some(id) = list.order.get(3).cloned() {
        *list.version.entry(id).or_default() += 1;
    }
    let window: Vec<(String, u64)> = refs(&list.order)
        .iter()
        .take(base)
        .map(|id| ((*id).to_owned(), list.digest_of(id)))
        .collect();
    assert_eq!(diff(&client.rows, &window).send, vec![3]);
}
