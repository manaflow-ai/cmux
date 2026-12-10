//! The kept-list cells of the volatility matrix: a phone that kept its list (rows, each row's
//! digest, the cursor) comes back after a batch of changes and asks only for what changed,
//! instead of reading the pages again.
//!
//! Two ways back, for each kind of change of the matrix and for no change at all:
//!
//! - `since`: the daemon still answers the cursor (the same run). The changed rows come in
//!   pages (`since` with `limit` and `after`), then `since` again from the first page's cursor
//!   until one page holds the answer.
//! - `digests`: the daemon cannot answer the cursor (here: a cursor of another run's epoch). It
//!   says which workspaces there are, in order, with each row's digest
//!   (`list-workspaces-digest-v1`); the phone keeps the rows whose digest it holds, reads the
//!   others by id (`rows`), and asks `since` from the cursor that reply gave.
//!
//! Every cell is scored as the matrix scores a read (gaps, duplicates, order errors, stale rows,
//! mismatch against the Mac's list now) and must be zero, and says the requests and the bytes
//! of the replies against those of reading the whole list as pages (`LIST-KEPT` lines).
//! More cells: a second batch that lands between two pages of the changed rows, and 300
//! changes each read by another client (300 reads that found a change: past the 256 ids the
//! ring held before, so the phone was answered stale and read its whole list again).

use super::*;
use base64::Engine as _;

/// What the phone kept.
struct Kept {
    rows: Vec<Value>,
    digests: HashMap<u64, Vec<u8>>,
    cursor: Value,
}

/// What coming back cost.
#[derive(Default)]
struct Cost {
    requests: usize,
    bytes: usize,
    path: &'static str,
}

fn digesting() -> MessageWriter {
    let (writer, _) = captured_writer();
    writer.set_list_digests(true);
    writer
}

fn ask(mux: &Arc<Mux>, writer: &MessageWriter, cost: &mut Cost, request: Value) -> Value {
    let reply = run_on(mux, writer, request);
    cost.requests += 1;
    cost.bytes += reply.to_string().len();
    reply
}

fn cursor_of(reply: &Value) -> Value {
    json!({"epoch": reply["epoch"], "seq": reply["seq"]})
}

fn digests_in(reply: &Value) -> Vec<Vec<u8>> {
    let text = reply["digests"].as_str().unwrap_or_default();
    let bytes = base64::engine::general_purpose::STANDARD_NO_PAD.decode(text).unwrap();
    bytes.chunks(6).map(<[u8]>::to_vec).collect()
}

/// The whole list read as pages (the read before this change), and what it cost.
fn whole_read(mac: &Mac, writer: &MessageWriter) -> (Kept, Cost) {
    let mut cost = Cost { path: "pages", ..Cost::default() };
    let first = ask(
        &mac.mux,
        writer,
        &mut cost,
        json!({"cmd": "list-workspaces", "limit": LIMIT, "snapshot": true}),
    );
    let id = first["snapshot"].clone();
    let mut held = rows(&first);
    let mut digests = held.iter().map(row_id).zip(digests_in(&first)).collect::<HashMap<_, _>>();
    let mut last = first.clone();
    while let Some(next) = last.get("next").and_then(Value::as_u64) {
        last = ask(
            &mac.mux,
            writer,
            &mut cost,
            json!({"cmd": "list-workspaces", "limit": LIMIT, "after": next, "snapshot": id}),
        );
        assert_ne!(last["snapshot_expired"], json!(true), "the snapshot expired mid-read");
        digests.extend(rows(&last).iter().map(row_id).zip(digests_in(&last)));
        held.extend(rows(&last));
    }
    let mut kept = Kept { rows: held, digests, cursor: cursor_of(&first) };
    catch_up(mac, writer, &mut kept, &mut cost, |_| {});
    (kept, cost)
}

/// `since` from what `kept` holds until one page holds the answer: the changed rows in pages,
/// `between` run once after the first page that has more after it.
fn catch_up(
    mac: &Mac,
    writer: &MessageWriter,
    kept: &mut Kept,
    cost: &mut Cost,
    mut between: impl FnMut(&[Value]),
) -> bool {
    let mut fired = false;
    for _ in 0..8 {
        let since = kept.cursor.clone();
        let first = ask(
            &mac.mux,
            writer,
            cost,
            json!({"cmd": "list-workspaces", "limit": LIMIT, "after": 0, "since": since}),
        );
        if first["since_stale"] == json!(true) {
            return reconcile(mac, writer, kept, cost, &first);
        }
        let mut page = first.clone();
        let mut pages = 1;
        loop {
            merge(&mut kept.rows, &page);
            let changed = page["changed"].as_array().unwrap();
            assert_eq!(digests_in(&page).len(), changed.len(), "a digest for each changed row");
            kept.digests.extend(changed.iter().map(row_id).zip(digests_in(&page)));
            let Some(next) = page.get("next").and_then(Value::as_u64) else { break };
            if !fired {
                fired = true;
                between(&kept.rows);
            }
            page = ask(
                &mac.mux,
                writer,
                cost,
                json!({"cmd": "list-workspaces", "limit": LIMIT, "after": next, "since": since}),
            );
            assert_eq!(page["delta"], json!(true), "{page}");
            pages += 1;
        }
        // The first page's order again, over the rows the later pages brought (a new workspace
        // of a later page is in it).
        if pages > 1 && first.get("order").is_some() {
            let order =
                json!({"delta": true, "changed": [], "removed": [], "order": first["order"]});
            merge(&mut kept.rows, &order);
        }
        kept.cursor = cursor_of(&first);
        if pages == 1 {
            assert!(first.get("tree_revision").is_some(), "one page is the tree at a revision");
            assert_eq!(first["total"], json!(kept.rows.len()), "the rows held are all of them");
            let ids = kept.rows.iter().map(row_id).collect::<HashSet<_>>();
            kept.digests.retain(|id, _| ids.contains(id));
            return true;
        }
    }
    panic!("the changed rows never came in one page with nothing changing");
}

/// The daemon could not answer the cursor and said which rows there are (`stale`): keep the
/// rows whose digest is held, read the others by id, then `since` from the cursor it gave.
fn reconcile(
    mac: &Mac,
    writer: &MessageWriter,
    kept: &mut Kept,
    cost: &mut Cost,
    stale: &Value,
) -> bool {
    cost.path = "digests";
    let order =
        stale["order"].as_array().unwrap().iter().filter_map(Value::as_u64).collect::<Vec<_>>();
    let digests = digests_in(stale);
    assert_eq!(digests.len(), order.len(), "{stale}");
    let mut by_id = by_id(&kept.rows);
    let differ = order
        .iter()
        .zip(&digests)
        .filter(|(id, digest)| kept.digests.get(id) != Some(digest) || !by_id.contains_key(id))
        .map(|(id, _)| *id)
        .collect::<Vec<_>>();
    kept.digests = order.iter().copied().zip(digests).collect();
    let mut from = 0;
    while from < differ.len() {
        let page = ask(
            &mac.mux,
            writer,
            cost,
            json!({"cmd": "list-workspaces", "limit": LIMIT, "rows": differ[from..]}),
        );
        let read = rows(&page);
        kept.digests.extend(read.iter().map(row_id).zip(digests_in(&page)));
        by_id.extend(read.iter().map(|row| (row_id(row), row.clone())));
        match page.get("next").and_then(Value::as_u64) {
            Some(next) => from += next as usize,
            None => break,
        }
    }
    kept.rows = order.iter().filter_map(|id| by_id.get(id).cloned()).collect();
    kept.cursor = cursor_of(stale);
    // What changed while the rows were read.
    catch_up(mac, writer, kept, cost, |_| {})
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Back {
    Since,
    Digests,
}

fn line(what: &str, path: &str, cost: &Cost, whole: &Cost, cell: &Cell, rows: usize) {
    eprintln!(
        "LIST-KEPT | {what} | {path} | {rows} | {} | {} | {} | {} | {} | {} | {} | {} | {} |",
        cost.requests,
        cost.bytes,
        whole.requests,
        whole.bytes,
        cell.gaps,
        cell.duplicates,
        cell.order_errors,
        cell.stale,
        cell.mismatch
    );
}

fn count() -> usize {
    std::env::var("CMUX_LIST_MATRIX_WORKSPACES")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(600)
}

/// A change of the matrix made while a kept list is away. The kept list holds every row, so
/// "close 500 undelivered" has none to pick from: it closes 500 of any then.
fn apply_while_away(mac: &Mac, change: Change, delivered: &HashSet<u64>, round: usize) {
    let all = ids_now(&mac.mux).iter().all(|id| delivered.contains(id));
    if matches!(change, Change::CloseUndelivered) && all {
        apply(mac, change, &HashSet::new(), round);
    } else if matches!(change, Change::Mixed) && all {
        // A quarter as delivered: "mixed" closes delivered rows, reorders what is left (more
        // than the 100 it moves), then closes undelivered ones.
        let some = ids_now(&mac.mux).into_iter().step_by(4).collect();
        apply(mac, change, &some, round);
    } else {
        apply(mac, change, delivered, round);
    }
}

#[test]
fn a_kept_list_comes_back_current_in_every_cell_without_reading_the_pages_again() {
    let count = count();
    let mut failures = Vec::new();
    eprintln!(
        "LIST-KEPT | change while away | path | rows | requests | reply bytes | requests (whole list) | reply bytes (whole list) | gaps | duplicates | order errors | stale | mismatch |"
    );
    let changes = std::iter::once(None).chain(Change::ALL.into_iter().map(Some));
    for (round, change) in changes.enumerate() {
        for back in [Back::Since, Back::Digests] {
            let mac = mac(&format!("list-kept-{round}-{back:?}"), count);
            let (mut kept, _) = whole_read(&mac, &digesting());
            assert_eq!(kept.rows, sidebar_now(&mac.mux), "the list as read");
            assert_eq!(kept.digests.len(), kept.rows.len(), "a digest for each row kept");
            let before = ids_now(&mac.mux).into_iter().collect::<HashSet<_>>();
            if let Some(change) = change {
                apply_while_away(&mac, change, &before, round);
            }
            if back == Back::Digests {
                kept.cursor = json!({"epoch": "0000000000000000", "seq": 1});
            }
            let mut cost = Cost { path: "since", ..Cost::default() };
            catch_up(&mac, &digesting(), &mut kept, &mut cost, |_| {});
            let now = sidebar_now(&mac.mux);
            let cell = score(&kept.rows, &now, &before);
            let (_, whole) = whole_read(&mac, &digesting());
            let what = change.map_or("nothing", Change::name);
            line(what, cost.path, &cost, &whole, &cell, now.len());
            assert_eq!(cost.path == "digests", back == Back::Digests, "{what}: the path taken");
            if !cell.clean() {
                eprintln!("LIST-KEPT differs: {}", first_difference(&kept.rows, &now));
                failures.push(format!("{what} {back:?}: {cell:?}"));
            }
            // Nothing changed: one request, and far less than the list.
            if change.is_none() && back == Back::Since {
                assert_eq!(cost.requests, 1);
                assert!(cost.bytes * 50 < whole.bytes, "{} of {} bytes", cost.bytes, whole.bytes);
            }
            if change.is_none() && back == Back::Digests {
                assert_eq!(cost.requests, 2, "the digests, then what changed since");
                assert!(cost.bytes * 10 < whole.bytes, "{} of {} bytes", cost.bytes, whole.bytes);
            }
            // Coming back never costs much more than the whole list.
            assert!(cost.bytes < whole.bytes * 2, "{what}: {} of {}", cost.bytes, whole.bytes);
            // The list it holds now is kept the same way: back again with nothing changed.
            let mut again = Cost::default();
            catch_up(&mac, &digesting(), &mut kept, &mut again, |_| {});
            assert_eq!(again.requests, 1, "{what}: a second return is one request");
            assert_eq!(kept.rows, sidebar_now(&mac.mux));
            mac.mux.shutdown();
        }
    }
    assert!(failures.is_empty(), "kept-list cells not zero: {failures:#?}");
}

/// A second batch lands between two pages of the changed rows, for each kind of change.
#[test]
fn a_batch_between_two_pages_of_the_changed_rows_is_caught() {
    let count = count();
    let mut failures = Vec::new();
    for (round, change) in Change::ALL.into_iter().enumerate() {
        let mac = mac(&format!("list-kept-between-{round}"), count);
        let (mut kept, _) = whole_read(&mac, &digesting());
        let before = ids_now(&mac.mux).into_iter().collect::<HashSet<_>>();
        // More changed rows than one page holds.
        apply(&mac, Change::ResizingRenames, &before, 90 + round);
        let mut cost = Cost { path: "since", ..Cost::default() };
        let mut fired = false;
        catch_up(&mac, &digesting(), &mut kept, &mut cost, |held| {
            fired = true;
            let delivered = held.iter().map(row_id).collect();
            apply_while_away(&mac, change, &delivered, round);
        });
        assert!(fired, "500 long names are more than one page of changed rows");
        let now = sidebar_now(&mac.mux);
        let cell = score(&kept.rows, &now, &before);
        let (_, whole) = whole_read(&mac, &digesting());
        let what = format!("renames, then {} between pages", change.name());
        line(&what, cost.path, &cost, &whole, &cell, now.len());
        if !cell.clean() {
            eprintln!("LIST-KEPT differs: {}", first_difference(&kept.rows, &now));
            failures.push(format!("{what}: {cell:?}"));
        }
        mac.mux.shutdown();
    }
    assert!(failures.is_empty(), "kept-list cells not zero: {failures:#?}");
}

/// 300 changes, each read by another client before the next: 300 reads that found a change.
/// The ring of 256 ids answered the phone's cursor stale after them; a cursor is now answered
/// however many reads came after it, with the rows that changed, once each.
#[test]
fn a_cursor_is_answered_after_more_changes_than_the_old_ring_held() {
    let mac = mac("list-kept-long-away", count());
    let (mut kept, _) = whole_read(&mac, &digesting());
    let before = ids_now(&mac.mux).into_iter().collect::<HashSet<_>>();
    let ids = ids_now(&mac.mux);
    let (other, _) = captured_writer();
    let mut cursor = json!({"epoch": "", "seq": 0});
    for round in 0..300 {
        // 20 workspaces take every change.
        assert!(mac.mux.rename_workspace(ids[round % 20], format!("round {round}")));
        let read = run_on(&mac.mux, &other, json!({"cmd": "list-workspaces", "since": cursor}));
        cursor = cursor_of(&read);
    }
    let mut cost = Cost { path: "since", ..Cost::default() };
    catch_up(&mac, &digesting(), &mut kept, &mut cost, |_| {});
    assert_eq!(cost.path, "since", "answered from the cursor");
    assert_eq!(cost.requests, 1);
    let now = sidebar_now(&mac.mux);
    let cell = score(&kept.rows, &now, &before);
    let (_, whole) = whole_read(&mac, &digesting());
    line("300 changes, each read by another client", cost.path, &cost, &whole, &cell, now.len());
    assert!(cell.clean(), "{cell:?}: {}", first_difference(&kept.rows, &now));
    eprintln!(
        "LIST-RING | workspaces {} | record bytes {} |",
        now.len(),
        mac.mux.workspace_delta.record_bytes()
    );
    assert!(mac.mux.workspace_delta.record_bytes() < 64 * count().max(64));
    mac.mux.shutdown();
}
