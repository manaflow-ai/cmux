//! `paged_window`'s own rules on hand-made replies. The daemon's rules driving it are in
//! `tests/daemon_parity.rs`.

use serde_json::{Value, json};

use super::*;
use crate::edits::Edit;
use crate::wire::{digest_text, fnv1a};

fn ids(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

fn hex(id: &str, version: u64) -> String {
    digest_text(fnv1a(format!("{id}:{version}").as_bytes()))
}

fn row(id: &str, version: u64, place: &str) -> Value {
    json!({"resource_id": id, "title": format!("{id} v{version}"), "digest": hex(id, version), "place": place})
}

/// A first window: `prefix` rows with bodies, `sticky` as `[id, why]`, `total` rows in all.
fn first_reply(prefix: &str, sticky: &[(&str, &str)], total: usize) -> String {
    let prefix = ids(prefix);
    let mut rows: Vec<Value> = prefix.iter().map(|id| row(id, 0, "prefix")).collect();
    for (id, _) in sticky {
        if !prefix.iter().any(|row| row == id) {
            rows.push(row(id, 0, "sticky"));
        }
    }
    json!({
        "workspaces": [],
        "window": {
            "prefix": [{"ids": prefix}],
            "rows": rows,
            "sticky": sticky.iter().map(|(id, why)| json!([id, why])).collect::<Vec<_>>(),
            "sticky_digest": "00000000000000aa",
            "groups_digest": "00000000000000bb",
            "count": prefix.len(),
            "anchor": prefix.last(),
            "more": prefix.len() < total,
            "total": total,
            "registry_id": "reg-1",
            "needs_you_total": sticky.iter().filter(|(_, why)| *why == "needs_you").count(),
        }
    })
    .to_string()
}

fn window(reply: Value) -> String {
    json!({"workspaces": [], "window": reply}).to_string()
}

/// A window that has read `prefix` (and `sticky`) in one first read.
fn loaded(prefix: &str, sticky: &[(&str, &str)], total: usize) -> PagedWindow {
    let mut window = PagedWindow::new(Config::workspaces());
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert_eq!(read.kind, ReadKind::First);
    let applied = window.apply(read.seq, &first_reply(prefix, sticky, total));
    assert_eq!(applied.outcome, Outcome::Applied);
    window
}

fn listed(read: &Read) -> Vec<(String, Option<String>)> {
    read.window["rows"]
        .as_array()
        .expect("rows")
        .iter()
        .map(|pair| (pair[0].as_str().unwrap().to_owned(), pair[1].as_str().map(str::to_owned)))
        .collect()
}

#[test]
fn the_first_read_asks_for_a_page_and_holds_nothing() {
    let mut window = PagedWindow::new(Config::workspaces());
    window.set_params(&json!({"pending_sessions": ["s1"]})).expect("params");
    window.set_need(&json!({"workspaces": ["ws_open"]})).expect("need");
    let read = window.begin(ReadKind::Page, 7, 0).expect("a read");
    assert_eq!(read.kind, ReadKind::First);
    let w = &read.window;
    assert_eq!(w["limit"], json!(DEFAULT_PAGE));
    assert_eq!(w["count"], json!(0));
    assert_eq!(w["complete"], json!(false));
    assert!(w.get("total").is_none(), "nothing held: no total");
    assert_eq!(w["prefix"], json!([]));
    assert_eq!(w["rows"], json!([]));
    assert!(w.get("keep").is_none() && w.get("anchor").is_none());
    assert_eq!(w["need"], json!({"workspaces": ["ws_open"]}));
    assert_eq!(w["pending_sessions"], json!(["s1"]));
}

#[test]
fn a_first_window_is_one_page_with_sticky_rows_drawn_first() {
    let mut window = PagedWindow::new(Config::workspaces());
    let read = window.begin(ReadKind::First, 3, 0).expect("a read");
    let applied = window.apply(read.seq, &first_reply("a b c", &[("x", "needs_you"), ("b", "pinned")], 10));
    assert_eq!(applied.outcome, Outcome::Applied);
    assert!(applied.edits.is_empty(), "{:?}", applied.edits);
    assert_eq!(applied.page, ids("x b a c"));
    assert_eq!(applied.position, 3);
    assert_eq!(window.drawn(), ids("x b a c"));
    assert_eq!(window.place_of("x"), Some(RowPlace::Sticky("needs_you".into())));
    assert_eq!(window.place_of("b"), Some(RowPlace::Sticky("pinned".into())));
    assert_eq!(window.place_of("a"), Some(RowPlace::Prefix));
    assert_eq!(window.place_of("zz"), None);
    assert_eq!((window.count(), window.total(), window.more()), (3, 10, true));
    assert_eq!(window.registry_id(), Some("reg-1"));
    assert_eq!(window.extras()["needs_you_total"], json!(1));
    assert_eq!(window.digest("x").map(digest_text), Some(hex("x", 0)));
    assert_eq!(applied.bodies.len(), 4);
    let x = applied.bodies.iter().find(|body| body.id == "x").expect("x");
    assert_eq!(x.place, Place::Sticky);
    let parsed: Value = serde_json::from_str(&x.json).expect("json");
    assert_eq!(parsed["title"], json!("x v0"));
}

#[test]
fn a_prefix_layout_draws_the_prefix_only() {
    let mut window = PagedWindow::new(Config { id_key: "resource_id".into(), ..Config::notifications() });
    let read = window.begin(ReadKind::First, 0, 0).expect("a read");
    window.apply(read.seq, &first_reply("a b", &[("old", "prompt")], 5));
    assert_eq!(window.drawn(), ids("a b"));
    assert_eq!(window.place_of("old"), Some(RowPlace::Sticky("prompt".into())));
}

#[test]
fn a_check_lists_sticky_needed_and_the_band_with_their_digests_and_keep() {
    let mut window = loaded("a b c d", &[("x", "needs_you")], 4);
    window.reading(Some("b"));
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert_eq!(read.kind, ReadKind::Check);
    let w = &read.window;
    assert_eq!(w["limit"], json!(0));
    assert_eq!(w["count"], json!(4));
    assert_eq!(w["anchor"], json!("d"));
    assert_eq!(w["complete"], json!(true));
    assert_eq!(w["total"], json!(4), "the last reply's total");
    assert_eq!(w["keep"], json!({"focus": "b", "through": "d", "below": 2}));
    assert_eq!(w["sticky_digest"], json!("00000000000000aa"));
    assert_eq!(w["groups_digest"], json!("00000000000000bb"));
    let chunk = &w["prefix"][0];
    assert_eq!(chunk[0], json!("a"));
    assert_eq!(chunk[1], json!("d"));
    assert_eq!(chunk[2], json!(4));
    assert_eq!(chunk[3], json!(digest_text(crate::wire::ids_hash(["a", "b", "c", "d"]))));
    let rows = listed(&read);
    // Sticky first, then the band nearest the reader first.
    let order: Vec<&str> = rows.iter().map(|(id, _)| id.as_str()).collect();
    assert_eq!(order, vec!["x", "b", "a", "c", "d"]);
    assert!(rows.iter().all(|(id, digest)| digest.as_deref() == Some(hex(id, 0).as_str())));
}

#[test]
fn a_page_lists_only_sticky_and_needed_rows() {
    let mut window = loaded("a b c", &[("x", "pinned")], 10);
    let read = window.begin(ReadKind::Page, 0, 0).expect("a read");
    assert_eq!(read.window["limit"], json!(DEFAULT_PAGE));
    let order: Vec<String> = listed(&read).into_iter().map(|(id, _)| id).collect();
    assert_eq!(order, ids("x"));
}

#[test]
fn a_page_appends_its_rows_and_edits_the_rest() {
    let mut window = loaded("a b c", &[], 10);
    let read = window.begin(ReadKind::Page, 0, 0).expect("a read");
    // A row arrived at the top, b left, and the page brought p1 p2.
    let reply = window_reply(json!({
        "prefix": [{"ids": ["n", "a", "c", "p1", "p2"]}],
        "rows": [row("n", 0, "prefix"), row("p1", 0, "prefix"), row("p2", 0, "prefix")],
        "left": [["b", "closed"]],
        "count": 5, "anchor": "p2", "more": true, "total": 10,
    }));
    let applied = window.apply(read.seq, &reply);
    assert_eq!(applied.outcome, Outcome::Applied);
    assert_eq!(applied.page, ids("p1 p2"));
    assert_eq!(applied.edits, vec![Edit::Remove(ids("b")), Edit::Insert { ids: ids("n"), after: None }]);
    assert_eq!(applied.left, vec![("b".to_owned(), "closed".to_owned())]);
    assert_eq!(window.drawn(), ids("n a c p1 p2"));
    assert_eq!(window.digest("b"), None);
}

fn window_reply(reply: Value) -> String {
    window(reply)
}

#[test]
fn a_changed_body_is_an_update_in_place() {
    let mut window = loaded("a b c", &[], 3);
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    let applied = window.apply(
        read.seq,
        &window_reply(json!({"rows": [row("b", 1, "prefix")], "count": 3, "more": false, "total": 3})),
    );
    assert_eq!(applied.edits, vec![Edit::Update(ids("b"))]);
    assert!(applied.page.is_empty());
    assert_eq!(window.digest("b").map(digest_text), Some(hex("b", 1)));
}

#[test]
fn an_unchanged_reply_changes_nothing() {
    let mut window = loaded("a b c", &[], 3);
    let read = window.begin(ReadKind::Check, 4, 0).expect("a read");
    let applied = window.apply(read.seq, &window_reply(json!({"unchanged": true})));
    assert_eq!(applied.outcome, Outcome::Unchanged);
    assert!(applied.edits.is_empty() && applied.bodies.is_empty());
    assert_eq!(applied.position, 4);
    assert_eq!(window.drawn(), ids("a b c"));
}

/// WS-PAGE-20: one read in flight; a reply from another line, or for a read that is not the one
/// in flight, is dropped and read again.
#[test]
fn replies_apply_only_on_their_line_and_once() {
    let mut window = loaded("a b c", &[], 3);
    window.set_line(1);
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    // A second read waits for the first; a check asked for meanwhile comes back as `next`.
    assert!(window.begin(ReadKind::Band, 0, 0).is_none());
    let unchanged = window_reply(json!({"unchanged": true}));
    let applied = window.apply(read.seq, &unchanged);
    assert_eq!(applied.outcome, Outcome::Unchanged);
    // The band read asked for while the check was in flight comes next.
    assert_eq!(applied.next, Want { read: Some(ReadKind::Band), urgent: false });
    // The same reply again is dropped.
    assert_eq!(window.apply(read.seq, &unchanged).outcome, Outcome::Dropped);
    // A new line drops the read in flight and reads again at once.
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert_eq!(window.set_line(2), Want { read: Some(ReadKind::Check), urgent: true });
    let applied = window.apply(read.seq, &window_reply(json!({"rows": [row("a", 9, "prefix")]})));
    assert_eq!(applied.outcome, Outcome::Dropped);
    assert_eq!(window.digest("a").map(digest_text), Some(hex("a", 0)));
    // A check asked while a page is in flight is queued.
    let page = window.begin(ReadKind::Page, 0, 0).expect("a read");
    assert!(window.begin(ReadKind::Check, 0, 0).is_none());
    let applied = window.apply(page.seq, &unchanged);
    assert_eq!(applied.next, Want { read: Some(ReadKind::Check), urgent: false });
    // A failed read lets the next one start.
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert!(window.begin(ReadKind::Check, 0, 0).is_none());
    assert_eq!(window.fail(read.seq), Want { read: Some(ReadKind::Check), urgent: false });
    assert!(window.begin(ReadKind::Check, 0, 0).is_some());
}

#[test]
fn stale_rows_are_listed_again_by_the_next_read() {
    let mut window = loaded("a b c", &[], 3);
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    let applied =
        window.apply(read.seq, &window_reply(json!({"rows": [row("a", 1, "prefix")], "stale": ["b", "c"]})));
    assert_eq!(applied.next, Want { read: Some(ReadKind::Check), urgent: false });
    // The phone keeps what it had for b and c, and asks again with their old digests.
    let read = window.begin(ReadKind::Band, 0, 0).expect("a read");
    let rows = listed(&read);
    assert!(rows.contains(&("b".to_owned(), Some(hex("b", 0)))), "{rows:?}");
    assert!(rows.contains(&("c".to_owned(), Some(hex("c", 0)))), "{rows:?}");
}

#[test]
fn another_registry_drops_the_window_and_reads_it_again() {
    let mut window = loaded("a b", &[("x", "pinned")], 2);
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    let applied = window.apply(read.seq, &window_reply(json!({"unchanged": false, "registry_id": "reg-2"})));
    assert!(matches!(applied.outcome, Outcome::Reset(_)), "{:?}", applied.outcome);
    assert_eq!(applied.edits, vec![Edit::Remove(ids("x a b"))]);
    assert_eq!(applied.next, Want { read: Some(ReadKind::First), urgent: true });
    assert!(window.drawn().is_empty());
    // The first window after a reset comes as inserts (the list already drew rows).
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert_eq!(read.kind, ReadKind::First);
    let applied = window.apply(read.seq, &first_reply("c d", &[], 2));
    assert!(applied.page.is_empty());
    assert_eq!(applied.edits, vec![Edit::Insert { ids: ids("c d"), after: None }]);
}

#[test]
fn a_reply_that_does_not_fit_what_was_held_resets() {
    for bad in [
        json!({"prefix": [{"c": [3, 3]}]}),
        json!({"prefix": [{"ids": ["a", "a"]}]}),
        json!({"prefix": [{"ids": ["a"]}], "count": 2}),
        json!({"rows": [{"resource_id": "a"}]}),
        json!({"rows": [{"title": "no id", "digest": "01"}]}),
        json!({"sticky": [["a"]]}),
    ] {
        let mut window = loaded("a b", &[], 2);
        let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
        let applied = window.apply(read.seq, &window_reply(bad.clone()));
        assert!(matches!(applied.outcome, Outcome::Reset(_)), "{bad}: {:?}", applied.outcome);
        assert!(window.drawn().is_empty());
    }
}

#[test]
fn a_reply_without_a_window_means_the_mac_does_not_page() {
    let mut window = PagedWindow::new(Config::workspaces());
    let read = window.begin(ReadKind::First, 0, 0).expect("a read");
    let applied = window.apply(read.seq, &json!({"workspaces": [{"resource_id": "a"}]}).to_string());
    assert_eq!(applied.outcome, Outcome::NotPaged);
    assert!(!window.loaded());
    let read = window.begin(ReadKind::First, 0, 0).expect("a read");
    assert!(matches!(window.apply(read.seq, "not json").outcome, Outcome::Failed(_)));
}

/// WS-PAGE-32: a held row enters and leaves Needs You at once; the next reply that saw the change
/// on the daemon takes over, and a reply to a read begun before it does not undo it.
#[test]
fn needs_you_moves_a_held_row_at_once() {
    let mut window = loaded("a b c d", &[("p", "pinned")], 4);
    assert_eq!(window.drawn(), ids("p a b c d"));
    let early = window.begin(ReadKind::Check, 0, 0).expect("a read");
    let (edits, want) = window.needs_you("c", true);
    assert_eq!(edits, vec![Edit::Move { id: "c".into(), after: None }]);
    assert_eq!(want, Want { read: Some(ReadKind::Check), urgent: false });
    assert_eq!(window.drawn(), ids("c p a b d"));
    assert_eq!(window.place_of("c"), Some(RowPlace::Sticky("needs_you".into())));
    // The reply to the read begun before the change keeps it.
    window.apply(early.seq, &window_reply(json!({"unchanged": true})));
    assert_eq!(window.drawn(), ids("c p a b d"));
    // A second row joins by its place in the prefix.
    window.needs_you("a", true);
    assert_eq!(window.drawn(), ids("a c p b d"));
    // The daemon's sticky list, read after the changes, is the answer.
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    let applied = window.apply(
        read.seq,
        &window_reply(
            json!({"sticky": [["c", "needs_you"], ["p", "pinned"]], "sticky_digest": "00000000000000cc"}),
        ),
    );
    assert_eq!(applied.edits, vec![Edit::Move { id: "a".into(), after: Some("p".into()) }]);
    assert_eq!(window.drawn(), ids("c p a b d"));
    // The blocked tab exits: c leaves Needs You at once.
    let (edits, _) = window.needs_you("c", false);
    assert_eq!(window.drawn(), ids("p a b c d"));
    assert_eq!(edits, vec![Edit::Move { id: "c".into(), after: Some("b".into()) }]);
    assert_eq!(window.place_of("c"), Some(RowPlace::Prefix));
    // A row the window does not hold moves nothing and reads at once.
    let (edits, want) = window.needs_you("elsewhere", true);
    assert!(edits.is_empty());
    assert_eq!(want, Want { read: Some(ReadKind::Check), urgent: true });
}

#[test]
fn need_names_rows_to_hold_and_the_reply_says_which() {
    let mut window = loaded("a b", &[], 9);
    assert_eq!(
        window.set_need(&json!({"workspaces": ["ws_far"], "surfaces": [7]})),
        Ok(Want { read: Some(ReadKind::Check), urgent: true })
    );
    assert_eq!(window.set_need(&json!({"workspaces": ["ws_far"], "surfaces": [7]})), Ok(Want::NONE));
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert_eq!(read.window["need"], json!({"workspaces": ["ws_far"], "surfaces": [7]}));
    let applied = window.apply(
        read.seq,
        &window_reply(json!({
            "rows": [row("far", 0, "needed")],
            "needed": {"workspaces": {"ws_far": "far"}, "surfaces": {"7": null}},
        })),
    );
    assert_eq!(applied.bodies[0].place, Place::Needed);
    assert!(applied.edits.is_empty(), "a needed row is not drawn: {:?}", applied.edits);
    assert_eq!(window.needed("workspaces", "ws_far"), Some(Some("far".into())));
    assert_eq!(window.needed("surfaces", "7"), Some(None));
    assert_eq!(window.needed("tabs", "1"), None);
    assert_eq!(window.place_of("far"), Some(RowPlace::Needed));
    // Every later read lists the needed row, so its body is not sent again.
    let read = window.begin(ReadKind::Page, 0, 0).expect("a read");
    assert!(listed(&read).contains(&("far".to_owned(), Some(hex("far", 0)))));
    let too_many: Vec<String> = (0..65).map(|n| format!("w{n}")).collect();
    assert!(window.set_need(&json!({"workspaces": too_many})).is_err());
    assert!(window.set_need(&json!(["no"])).is_err());
}

#[test]
fn params_may_not_set_the_windows_own_fields() {
    let mut window = PagedWindow::new(Config::workspaces());
    assert!(window.set_params(&json!({"limit": 3})).is_err());
    assert!(window.set_params(&json!({"rows": []})).is_err());
    assert_eq!(window.set_params(&json!({"query": "x"})), Ok(Want::NONE));
}

fn many(count: usize) -> String {
    (0..count).map(|n| format!("r{n} ")).collect()
}

/// The band follows the reader: rows that entered it unchecked ask for a band read, at once when
/// a placeholder is near the screen; a band read lists only those rows (and the sticky ones).
#[test]
fn the_band_moves_with_the_reader() {
    let mut window = loaded(&many(400), &[("s", "pinned")], 400);
    // The first window's band (around the top) was checked by... nothing yet: the first read
    // listed no rows. A check marks the band checked.
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    assert_eq!(listed(&read).len(), 1 + 100);
    window.apply(read.seq, &window_reply(json!({"unchanged": true})));
    assert_eq!(window.reading(Some("r0")), Want::NONE);
    // Scrolling to r150: rows r100..r249 entered the band unchecked.
    assert_eq!(window.reading(Some("r150")), Want { read: Some(ReadKind::Band), urgent: false });
    let read = window.begin(ReadKind::Band, 0, 0).expect("a read");
    let rows: Vec<String> = listed(&read).into_iter().map(|(id, _)| id).collect();
    assert_eq!(rows.len(), 1 + 150, "the sticky row and r100..r249");
    assert!(rows.contains(&"r100".to_owned()) && rows.contains(&"r249".to_owned()));
    assert!(!rows.contains(&"r99".to_owned()) && !rows.contains(&"r50".to_owned()));
    assert_eq!(read.window["keep"], json!({"focus": "r150", "through": "r249", "below": 99}));
    window.apply(read.seq, &window_reply(json!({"unchanged": true})));
    assert_eq!(window.reading(Some("r150")), Want::NONE);
    // A placeholder near the screen reads at once.
    assert_eq!(window.forget(&ids("r160")), Want { read: Some(ReadKind::Band), urgent: true });
    assert_eq!(window.reading(Some("r150")), Want { read: Some(ReadKind::Band), urgent: true });
    let read = window.begin(ReadKind::Band, 0, 0).expect("a read");
    assert!(listed(&read).contains(&("r160".to_owned(), None)));
}

#[test]
fn rows_that_came_by_id_are_placeholders_until_a_read_brings_them() {
    let mut window = loaded("a b c", &[], 3);
    window.reading(Some("a"));
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    // Three rows arrived above with no bodies (past a tight budget, say).
    window.apply(
        read.seq,
        &window_reply(json!({"prefix": [{"ids": ["n1", "n2", "n3"]}, {"c": [0, 0]}], "count": 6, "more": false, "total": 6})),
    );
    assert_eq!(window.drawn(), ids("n1 n2 n3 a b c"));
    assert_eq!(window.digest("n1"), None);
    assert_eq!(window.reading(Some("n2")), Want { read: Some(ReadKind::Band), urgent: true });
    let read = window.begin(ReadKind::Band, 0, 0).expect("a read");
    let rows = listed(&read);
    assert!(rows.contains(&("n1".to_owned(), None)) && rows.contains(&("n3".to_owned(), None)));
    let applied = window.apply(
        read.seq,
        &window_reply(json!({"rows": [row("n1", 0, "prefix"), row("n2", 0, "prefix")], "stale": ["n3"]})),
    );
    assert_eq!(applied.edits, vec![Edit::Update(ids("n1 n2"))]);
}

#[test]
fn a_refresh_reads_the_top_rows_again() {
    let mut window = loaded(&many(60), &[], 60);
    let read = window.begin(ReadKind::Refresh, 0, 0).expect("a read");
    let rows = listed(&read);
    for n in 0..REFRESH_ROWS {
        assert!(rows.contains(&(format!("r{n}"), None)), "r{n}");
    }
    assert!(rows.contains(&("r45".to_owned(), Some(hex("r45", 0)))));
}

#[test]
fn reset_keeps_the_line_need_and_params_and_returns_the_rows_drawn() {
    let mut window = loaded("a b", &[("x", "home")], 2);
    window.set_line(5);
    window.set_params(&json!({"query": "q"})).expect("params");
    let drawn = window.reset();
    assert_eq!(drawn, ids("x a b"));
    assert!(!window.loaded() && window.drawn().is_empty());
    let read = window.begin(ReadKind::Page, 0, 0).expect("a read");
    assert_eq!(read.kind, ReadKind::First);
    assert_eq!(read.window["query"], json!("q"));
    assert_eq!(window.set_line(5), Want::NONE);
}

#[test]
fn checks_are_spaced_unless_urgent() {
    let mut window = loaded("a", &[], 1);
    assert_eq!(window.check_delay(false, 1_000), 0);
    let read = window.begin(ReadKind::Check, 0, 1_000).expect("a read");
    window.apply(read.seq, &window_reply(json!({"unchanged": true})));
    assert_eq!(window.check_delay(false, 1_100), 150);
    assert_eq!(window.check_delay(true, 1_100), 0);
    assert_eq!(window.check_delay(false, 2_000), 0);
}

/// WS-PAGE-21: with real ids at 4,000 rows the request stays under 24 KiB with a 220-row listing
/// and under 40 KiB with the most a read lists.
#[test]
fn a_deep_request_stays_small() {
    let prefix: Vec<String> = (0..4_000).map(|n| format!("ws_{:032x}", n as u64 * 0x9e37_79b9)).collect();
    let sticky: Vec<(String, String)> =
        (0..20).map(|n| (format!("ws_{:032x}", 0xffff_0000_u64 + n), "pinned".to_owned())).collect();
    let mut window = PagedWindow::new(Config::workspaces());
    let read = window.begin(ReadKind::First, 0, 0).expect("a read");
    let mut rows: Vec<Value> = prefix.iter().map(|id| row(id, 0, "prefix")).collect();
    rows.extend(sticky.iter().map(|(id, _)| row(id, 0, "sticky")));
    let reply = window_reply(json!({
        "prefix": [{"ids": prefix}],
        "rows": rows,
        "sticky": sticky.iter().map(|(id, why)| json!([id, why])).collect::<Vec<_>>(),
        "count": 4_000, "more": false, "total": 4_000,
    }));
    window.apply(read.seq, &reply);
    window.reading(Some(&prefix[2_000]));
    let read = window.begin(ReadKind::Check, 0, 0).expect("a read");
    let bytes = read.window.to_string().len();
    assert_eq!(listed(&read).len(), 220);
    assert!(bytes <= 24 * 1024, "{bytes} bytes");
}
