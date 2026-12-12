//! The volatility matrix of `list-workspaces-snapshot-v1`: a batch of changes lands exactly
//! between page k and page k+1 of a whole-list read (after the first page, in the middle, before
//! the last), for each kind of change the Mac makes while a phone reads its list. Each read is
//! done twice: as live-cursor pages (`after` over the tree as it is now, the read before snapshots:
//! the control), and as snapshot pages plus the `since` catch-up the phone sends after them.
//!
//! Every cell counts, against the Mac's list after the read: rows missing that existed before the
//! read and still exist (gaps), rows read twice (duplicates), rows out of the Mac's order (the rows
//! off its longest in-order run), rows closed or holding older values (stale), and whether the list
//! is the Mac's, row for row (mismatch), and whether the catch-up was `since_stale` so the list was
//! read again (before the ring kept a held snapshot's cursor, every batch past its 256 ids was).
//! The snapshot path must be zero in every cell, that count included; the control
//! shows what the snapshot removes (the phone's old path also replays the events it received while
//! it read, which this daemon-side control does not; the phone's own matrix covers that).
//!
//! `CMUX_LIST_MATRIX_WORKSPACES` sets the list size (default 600; Aziz's Mac holds about 3,500).
//! The table prints as `LIST-MATRIX` lines.

use super::*;
use crate::workspace_registry::WorkspaceMutation;

/// When the batch lands: after which page (0-based) of `pages`.
#[derive(Clone, Copy, Debug)]
enum Point {
    AfterFirst,
    Middle,
    BeforeLast,
}

impl Point {
    const ALL: [Point; 3] = [Point::AfterFirst, Point::Middle, Point::BeforeLast];

    fn page(self, pages: usize) -> usize {
        match self {
            Point::AfterFirst => 0,
            Point::Middle => pages / 2 - 1,
            Point::BeforeLast => pages - 2,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Point::AfterFirst => "after page 1",
            Point::Middle => "middle",
            Point::BeforeLast => "before last",
        }
    }
}

#[derive(Clone, Copy, Debug)]
enum Change {
    FarReorder,
    CloseDelivered,
    CloseUndelivered,
    BulkCreate,
    ResizingRenames,
    TabPinsAndAttention,
    GroupMoves,
    Mixed,
}

impl Change {
    const ALL: [Change; 8] = [
        Change::FarReorder,
        Change::CloseDelivered,
        Change::CloseUndelivered,
        Change::BulkCreate,
        Change::ResizingRenames,
        Change::TabPinsAndAttention,
        Change::GroupMoves,
        Change::Mixed,
    ];

    fn name(self) -> &'static str {
        match self {
            Change::FarReorder => "far reorders",
            Change::CloseDelivered => "close 500 delivered",
            Change::CloseUndelivered => "close 500 undelivered",
            Change::BulkCreate => "create 200",
            Change::ResizingRenames => "500 resizing renames",
            Change::TabPinsAndAttention => "tab pins + Needs You",
            Change::GroupMoves => "group moves",
            Change::Mixed => "mixed",
        }
    }
}

/// The Mac the matrix reads: `count` workspaces, every `TABBED`-th with a terminal tab (for pins
/// and attention marks), two groups holding some of them.
struct Mac {
    mux: Arc<Mux>,
    tabs: Vec<SurfaceId>,
}

const TABBED: usize = 50;

fn mac(name: &str, count: usize) -> Mac {
    let mux = Mux::new_for_test(name, SurfaceOptions::default());
    let mut tabs = Vec::new();
    for index in 0..count {
        if index % TABBED == 0 {
            let surface = mux.new_workspace(Some(format!("w{index}")), Some((80, 24))).unwrap();
            tabs.push(surface.id);
        } else {
            mux.create_empty_workspace(Some(format!("w{index}")), None, None).unwrap();
        }
    }
    for group in ["build", "review"] {
        mux.create_workspace_group(Some(group.into()), group.into(), None, false, None).unwrap();
    }
    let keys = keys(&mux);
    for (index, key) in keys.iter().enumerate() {
        let group = match index % 10 {
            3 => "build",
            7 => "review",
            _ => continue,
        };
        move_to_group(&mux, key, Some(group));
    }
    // Half of the tabs start marked: the batch clears some and marks others.
    for (index, tab) in tabs.iter().enumerate() {
        if index % 2 == 0 {
            set_attention(&mux, *tab, true);
        }
    }
    Mac { mux, tabs }
}

fn keys(mux: &Mux) -> Vec<String> {
    mux.with_state(|state| state.workspaces.iter().map(|ws| ws.key.clone()).collect())
}

fn ids_now(mux: &Mux) -> Vec<WorkspaceId> {
    mux.with_state(|state| state.workspaces.iter().map(|ws| ws.id).collect())
}

fn move_to_group(mux: &Mux, key: &str, group: Option<&str>) {
    mux.move_workspace_to_group(
        None,
        Some(key),
        group.map(str::to_string),
        None,
        None,
        None,
        &WorkspaceMutation::daemon_local("list-matrix"),
    )
    .unwrap();
}

fn set_attention(mux: &Arc<Mux>, surface: SurfaceId, on: bool) {
    let tab = mux.with_state(|state| state.resource_indexes.tab_ids[&surface].to_string());
    let request = json!({
        "protocol": "cmux.protocol/2",
        "type": "request",
        "id": format!("attention-{tab}-{on}"),
        "operation": "tab.update",
        "params": {"machine": "current", "session": "current", "tab": tab,
                   "attention": if on { json!("Approve the plan") } else { Value::Null }},
        "idempotency_key": crate::workspace_registry::new_uuid_v4(),
    });
    let reply = crate::resource_router::handle_resource_message(mux, &request.to_string()).unwrap();
    assert_eq!(reply["ok"], json!(true), "{reply}");
}

/// The batch of `change`, made with the rows the phone holds so far (`delivered`, by id).
fn apply(mac: &Mac, change: Change, delivered: &HashSet<u64>, round: usize) {
    let mux = &mac.mux;
    let ids = ids_now(mux);
    let n = ids.len();
    match change {
        Change::FarReorder => {
            // The last 100 to the top, then the (new) first 100 to the bottom.
            for id in ids[n - 100..].iter().rev() {
                assert!(mux.move_workspace(*id, 0));
            }
            for id in ids_now(mux)[..100].to_vec() {
                assert!(mux.move_workspace(id, n - 1));
            }
        }
        Change::CloseDelivered | Change::CloseUndelivered => {
            let want = matches!(change, Change::CloseDelivered);
            let closing = ids
                .iter()
                .filter(|id| delivered.contains(*id) == want)
                .take(500)
                .copied()
                .collect::<Vec<_>>();
            assert!(!closing.is_empty(), "{change:?}: nothing to close");
            for id in closing {
                assert!(mux.close_workspace(id));
            }
        }
        Change::BulkCreate => {
            for index in 0..200 {
                mux.create_empty_workspace(Some(format!("new {round}.{index}")), None, None)
                    .unwrap();
            }
        }
        Change::ResizingRenames => {
            // Every few rows across the whole list: long names push later rows to the next page,
            // short ones pull them back.
            let step = (n / 500).max(1);
            for (index, id) in ids.iter().step_by(step).take(500).enumerate() {
                let name = if index % 2 == 0 {
                    format!("{index} {}", "a much longer task name ".repeat(12))
                } else {
                    format!("{index}")
                };
                assert!(mux.rename_workspace(*id, name));
            }
        }
        Change::TabPinsAndAttention => {
            for (index, tab) in mac.tabs.iter().enumerate() {
                if mux.with_state(|state| state.resource_indexes.tab_ids.contains_key(tab)) {
                    set_attention(mux, *tab, index % 2 == 1);
                    mux.set_tab_pinned_as(&crate::Actor::Daemon, *tab, index % 3 == 0).unwrap();
                }
            }
        }
        Change::GroupMoves => {
            // 300 rows change group (into one, out of one, between them), and the groups swap.
            let keys = keys(mux);
            let step = (keys.len() / 300).max(1);
            for (index, key) in keys.iter().step_by(step).take(300).enumerate() {
                let group = [Some("build"), Some("review"), None][index % 3];
                move_to_group(mux, key, group);
            }
            mux.move_workspace_group("review", 0).unwrap();
        }
        Change::Mixed => {
            for (index, part) in [
                Change::ResizingRenames,
                Change::CloseDelivered,
                Change::FarReorder,
                Change::BulkCreate,
                Change::CloseUndelivered,
                Change::TabPinsAndAttention,
                Change::GroupMoves,
            ]
            .into_iter()
            .enumerate()
            {
                apply(mac, part, delivered, round * 10 + index);
            }
        }
    }
}

/// One cell of the table.
#[derive(Default, Debug, PartialEq, Eq)]
struct Cell {
    gaps: usize,
    duplicates: usize,
    order_errors: usize,
    stale: usize,
    mismatch: usize,
}

impl Cell {
    fn clean(&self) -> bool {
        *self == Cell::default()
    }
}

/// `held` (what the phone ends with) against `now` (the Mac's list): `before` holds the ids that
/// existed before the read.
fn score(held: &[Value], now: &[Value], before: &HashSet<u64>) -> Cell {
    let now_by_id = by_id(now);
    let held_ids = held.iter().map(row_id).collect::<Vec<_>>();
    let held_set = held_ids.iter().copied().collect::<HashSet<_>>();
    let duplicates = held_ids.len() - held_set.len();
    let gaps = now_by_id.keys().filter(|id| before.contains(id) && !held_set.contains(id)).count();
    let mut stale = 0;
    let mut seen = HashSet::new();
    for row in held {
        let id = row_id(row);
        if !seen.insert(id) {
            continue;
        }
        match now_by_id.get(&id) {
            Some(current) if current == row => {}
            _ => stale += 1,
        }
    }
    // Rows off the longest run in the Mac's order (patience sorting on the Mac's ranks).
    let rank =
        now.iter().enumerate().map(|(rank, row)| (row_id(row), rank)).collect::<HashMap<_, _>>();
    let mut tails: Vec<usize> = Vec::new();
    let mut common = 0;
    let mut first = HashSet::new();
    for id in &held_ids {
        let Some(&r) = rank.get(id) else { continue };
        if !first.insert(*id) {
            continue;
        }
        common += 1;
        match tails.binary_search(&r) {
            Ok(_) => {}
            Err(at) if at == tails.len() => tails.push(r),
            Err(at) => tails[at] = r,
        }
    }
    let order_errors = common - tails.len();
    let mismatch = usize::from(held != now);
    Cell { gaps, duplicates, order_errors, stale, mismatch }
}

const LIMIT: usize = 100_000;

/// The Mac's list now in sidebar order (what pages and the phone show), read as live pages with
/// nothing changing between them. The whole-tree reply is in the daemon's state order, which groups
/// make different.
fn sidebar_now(mux: &Arc<Mux>) -> Vec<Value> {
    let mut page = run(mux, json!({"cmd": "list-workspaces", "limit": LIMIT}));
    let mut joined = rows(&page);
    while let Some(next) = page.get("next").and_then(Value::as_u64) {
        page = run(mux, json!({"cmd": "list-workspaces", "limit": LIMIT, "after": next}));
        joined.extend(rows(&page));
    }
    joined
}

/// The control: live-cursor pages, the batch between page `at` and the next.
fn read_live(mac: &Mac, change: Change, at: usize, round: usize) -> Vec<Value> {
    let mut page = run(&mac.mux, json!({"cmd": "list-workspaces", "limit": LIMIT}));
    let mut joined = rows(&page);
    let mut index = 0;
    while let Some(next) = page.get("next").and_then(Value::as_u64) {
        if index == at {
            let delivered = joined.iter().map(row_id).collect();
            apply(mac, change, &delivered, round);
        }
        index += 1;
        page = run(&mac.mux, json!({"cmd": "list-workspaces", "limit": LIMIT, "after": next}));
        joined.extend(rows(&page));
    }
    joined
}

/// One whole read as the phone makes it: snapshot pages (read again from a new snapshot when one
/// expires), `between` run once after page `at`, then the catch-up. The first page, the joined
/// rows, the catch-up, and whether the pages were all of one snapshot taken before `between`.
fn read_once(
    mac: &Mac,
    writer: &MessageWriter,
    at: Option<usize>,
    mut between: impl FnMut(&[Value]),
    what: &str,
) -> (Vec<Value>, Value, bool) {
    let mut fired = at.is_none();
    let mut restarts = 0;
    let (first, joined) = loop {
        let first = run_on(
            &mac.mux,
            writer,
            json!({"cmd": "list-workspaces", "limit": LIMIT, "snapshot": true}),
        );
        let id = first["snapshot"].as_str().unwrap().to_string();
        let mut joined = rows(&first);
        let mut last = first.clone();
        let mut index = 0;
        while let Some(next) = last.get("next").and_then(Value::as_u64) {
            if Some(index) == at && !fired {
                fired = true;
                between(&joined);
            }
            index += 1;
            last = run_on(
                &mac.mux,
                writer,
                json!({"cmd": "list-workspaces", "limit": LIMIT, "after": next, "snapshot": id}),
            );
            if last["snapshot_expired"] == json!(true) {
                break;
            }
            joined.extend(rows(&last));
        }
        // A snapshot idle past its age (a batch that ran longer than that on a loaded host)
        // answers `snapshot_expired`; the phone then reads again from a new snapshot.
        if last["snapshot_expired"] == json!(true) {
            restarts += 1;
            eprintln!(
                "LIST-MATRIX restart {what}: the snapshot expired mid-read (idle past its age); read again"
            );
            assert!(restarts <= 3, "{what}: the snapshot expired on every read");
            continue;
        }
        break (first, joined);
    };
    let catch_up = run_on(
        &mac.mux,
        writer,
        json!({"cmd": "list-workspaces", "limit": LIMIT,
               "since": {"epoch": first["epoch"], "seq": first["seq"]}}),
    );
    (joined, catch_up, restarts == 0)
}

/// Snapshot pages, the batch between page `at` and the next, then the catch-up merged as the
/// phone merges it. Also checks that the pages alone are the Mac at the first page.
///
/// A batch that changes more rows than the delta ring holds (`WORKSPACE_DELTA_RING_IDS`) makes
/// the catch-up `since_stale`: the phone keeps the pages as read, with no revision, and its next
/// list reads the tree again (WholeListPages.swift). That next list is read here too, with
/// nothing changing under it; it must not be stale again. The count of such re-reads is returned.
fn read_snapshot_and_catch_up(
    mac: &Mac,
    change: Change,
    at: usize,
    round: usize,
) -> (Vec<Value>, usize) {
    let (writer, _) = captured_writer();
    let what = format!("{change:?} at page {at}");
    let at_start = sidebar_now(&mac.mux);
    let (joined, catch_up, one_snapshot) = read_once(
        mac,
        &writer,
        Some(at),
        |joined| {
            let delivered = joined.iter().map(row_id).collect();
            apply(mac, change, &delivered, round);
        },
        &what,
    );
    // A read that started again began after the batch: its pages are the Mac then.
    if one_snapshot {
        assert_eq!(joined, at_start, "{what}: the pages are the Mac at the first page");
    }
    if catch_up["since_stale"] != json!(true) {
        let mut held = joined;
        merge(&mut held, &catch_up);
        return (held, 0);
    }
    // The phone shows `joined` (the Mac before the batch, whole and in order) until its next list.
    let (joined, catch_up, _) = read_once(mac, &writer, None, |_| {}, &what);
    assert_ne!(
        catch_up["since_stale"],
        json!(true),
        "{what}: stale with nothing changing: {catch_up}"
    );
    let mut held = joined;
    merge(&mut held, &catch_up);
    (held, 1)
}

/// The first ids of `held` and of `now` where they first differ (a failing cell's evidence).
fn first_difference(held: &[Value], now: &[Value]) -> String {
    let (held, now) =
        (held.iter().map(row_id).collect::<Vec<_>>(), now.iter().map(row_id).collect::<Vec<_>>());
    let at = held.iter().zip(&now).position(|(a, b)| a != b).unwrap_or(held.len().min(now.len()));
    let cut = |ids: &[u64]| ids.iter().skip(at).take(12).copied().collect::<Vec<_>>();
    format!(
        "held {} rows, the Mac {}; from row {at}: held {:?}, the Mac {:?}",
        held.len(),
        now.len(),
        cut(&held),
        cut(&now)
    )
}

fn pages_of(mux: &Arc<Mux>) -> usize {
    let mut page = run(mux, json!({"cmd": "list-workspaces", "limit": LIMIT}));
    let mut pages = 1;
    while let Some(next) = page.get("next").and_then(Value::as_u64) {
        page = run(mux, json!({"cmd": "list-workspaces", "limit": LIMIT, "after": next}));
        pages += 1;
    }
    pages
}

#[test]
fn the_volatility_matrix_is_zero_on_the_snapshot_path() {
    let count: usize = std::env::var("CMUX_LIST_MATRIX_WORKSPACES")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(600);
    // `CMUX_LIST_MATRIX_ROUNDS=0,1` runs only those changes (by their place in `Change::ALL`):
    // a 3,500-workspace Mac takes minutes to build per cell, so the big matrix runs in parts.
    let only: Option<Vec<usize>> = std::env::var("CMUX_LIST_MATRIX_ROUNDS")
        .ok()
        .map(|value| value.split(',').filter_map(|part| part.trim().parse().ok()).collect());
    let mut failures = Vec::new();
    let mut control_hits = 0;
    eprintln!(
        "LIST-MATRIX | change | point | path | pages | gaps | duplicates | order errors | stale | mismatch | read again after a stale catch-up |"
    );
    for (round, change) in Change::ALL.into_iter().enumerate() {
        if only.as_ref().is_some_and(|rounds| !rounds.contains(&round)) {
            continue;
        }
        for point in Point::ALL {
            for snapshot in [false, true] {
                // A fresh Mac for every cell: each starts from the same list.
                let mac = mac(&format!("list-matrix-{round}-{point:?}-{snapshot}"), count);
                let pages = pages_of(&mac.mux);
                assert!(pages >= 4, "{count} workspaces take only {pages} pages");
                let at = point.page(pages);
                let before = ids_now(&mac.mux).into_iter().collect::<HashSet<_>>();
                let (held, reread) = if snapshot {
                    read_snapshot_and_catch_up(&mac, change, at, round)
                } else {
                    (read_live(&mac, change, at, round), 0)
                };
                let now = sidebar_now(&mac.mux);
                let cell = score(&held, &now, &before);
                let path = if snapshot { "snapshot + catch-up" } else { "live pages (control)" };
                eprintln!(
                    "LIST-MATRIX | {} | {} | {path} | {pages} | {} | {} | {} | {} | {} | {reread} |",
                    change.name(),
                    point.name(),
                    cell.gaps,
                    cell.duplicates,
                    cell.order_errors,
                    cell.stale,
                    cell.mismatch
                );
                // A batch past the unpinned ring (500 closes, 500 renames, the mixed 2,000) is
                // held for the snapshot's cursor: the catch-up answers it, the list is read once.
                if snapshot && reread > 0 {
                    failures.push(format!("{change:?} {point:?}: the list was read again"));
                }
                if snapshot && !cell.clean() {
                    eprintln!("LIST-MATRIX differs: {}", first_difference(&held, &now));
                    failures.push(format!("{change:?} {point:?}: {cell:?}"));
                }
                if !snapshot && !cell.clean() {
                    control_hits += 1;
                }
                mac.mux.shutdown();
            }
        }
    }
    eprintln!("LIST-MATRIX control cells with an error: {control_hits} of 24");
    assert!(failures.is_empty(), "snapshot cells not zero: {failures:#?}");
    // The control is a real control: live pages break under these changes.
    assert!(
        control_hits > 0 || only.is_some(),
        "no change broke the live pages: the matrix tests nothing"
    );
}

/// A rig, not a check: serves a Mac of `CMUX_LIST_MATRIX_WORKSPACES` workspaces (default 3,000,
/// each name padded to `CMUX_LIST_BENCH_NAME_BYTES`)
/// on the daemon's real socket at `CMUX_LIST_BENCH_SOCKET`, until the file `CMUX_LIST_BENCH_STOP`
/// exists. The iPhone link bench reads its list over a shaped link
/// (cmux-next-ios `link_list_bench --daemon-sock`).
#[test]
#[ignore = "a rig for link_list_bench: serves until its stop file exists"]
fn list_bench_serves_a_mac_on_a_socket() {
    let Ok(socket) = std::env::var("CMUX_LIST_BENCH_SOCKET") else { return };
    let stop = std::env::var("CMUX_LIST_BENCH_STOP").unwrap_or_else(|_| format!("{socket}.stop"));
    let count = std::env::var("CMUX_LIST_MATRIX_WORKSPACES")
        .ok()
        .and_then(|count| count.parse().ok())
        .unwrap_or(3000);
    let mac = mac("list-bench", count);
    // Rows as heavy on the wire as a Mac whose workspaces hold tabs: the rig's are empty, so each
    // name is padded to `CMUX_LIST_BENCH_NAME_BYTES`.
    let pad = std::env::var("CMUX_LIST_BENCH_NAME_BYTES")
        .ok()
        .and_then(|bytes| bytes.parse::<usize>().ok())
        .unwrap_or(0);
    if pad > 0 {
        for (index, id) in ids_now(&mac.mux).into_iter().enumerate() {
            mac.mux.rename_workspace(id, format!("w{index}-{}", "n".repeat(pad)));
        }
    }
    let path = serve(Arc::clone(&mac.mux), Some(socket.into())).unwrap();
    println!("LIST-BENCH serving {count} workspaces at {}", path.display());
    while !std::path::Path::new(&stop).exists() {
        std::thread::sleep(std::time::Duration::from_millis(200));
    }
}
