//! `list-workspaces-snapshot-v1`: pages from one copy of the tree join into the tree as it was
//! at the first page whatever changes between them, a `since` catch-up brings them to the tree
//! now, an expired snapshot says so, and a request without `snapshot` reads as before.

use super::super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::server::{Command, handle_command};
use std::collections::BTreeMap;

fn run_on(mux: &Arc<Mux>, writer: &MessageWriter, request: Value) -> Value {
    let command: Command = serde_json::from_value(request).unwrap();
    handle_command(mux, mux.local_test_client(0), command, writer).unwrap()
}

fn run(mux: &Arc<Mux>, request: Value) -> Value {
    let (writer, _) = captured_writer();
    run_on(mux, &writer, request)
}

fn session(name: &str, count: usize) -> (Arc<Mux>, Vec<WorkspaceId>) {
    let mux = Mux::new_for_test(name, SurfaceOptions::default());
    let mut ids = Vec::new();
    for index in 0..count {
        let created = mux.create_empty_workspace(Some(format!("w{index}")), None, None).unwrap();
        ids.push(created.workspace);
    }
    (mux, ids)
}

fn rows(reply: &Value) -> Vec<Value> {
    reply["workspaces"].as_array().cloned().unwrap_or_default()
}

fn row_id(row: &Value) -> u64 {
    row["id"].as_u64().unwrap()
}

/// The Mac's list now, in sidebar order, read in one live page.
fn mac_in_sidebar_order(mux: &Arc<Mux>) -> Vec<Value> {
    let page = run(mux, json!({"cmd": "list-workspaces", "limit": 100_000}));
    assert!(page.get("next").is_none(), "one page holds the test's list: {page}");
    rows(&page)
}

/// The Mac's list now, in sidebar order, read as live pages with nothing changing between them
/// (a list longer than one page).
fn mac_in_sidebar_order_paged(mux: &Arc<Mux>) -> Vec<Value> {
    let mut page = run(mux, json!({"cmd": "list-workspaces", "limit": 100_000}));
    let mut joined = rows(&page);
    while let Some(next) = page.get("next").and_then(Value::as_u64) {
        page = run(mux, json!({"cmd": "list-workspaces", "limit": 100_000, "after": next}));
        joined.extend(rows(&page));
    }
    joined
}

/// Reads every page of a snapshot, running `between` after each page that is not the last.
/// Returns the first page and the rows joined.
fn read_snapshot(
    mux: &Arc<Mux>,
    writer: &MessageWriter,
    limit: usize,
    mut between: impl FnMut(usize),
) -> (Value, Vec<Value>) {
    let first =
        run_on(mux, writer, json!({"cmd": "list-workspaces", "limit": limit, "snapshot": true}));
    let id = first["snapshot"].as_str().unwrap().to_string();
    let mut joined = rows(&first);
    let mut last = first.clone();
    let mut page = 0;
    while let Some(next) = last.get("next").and_then(Value::as_u64) {
        between(page);
        page += 1;
        last = run_on(
            mux,
            writer,
            json!({"cmd": "list-workspaces", "limit": limit, "after": next, "snapshot": id}),
        );
        assert_eq!(last["snapshot"], json!(id), "{last}");
        for field in ["workspace_revision", "registry_id", "generation", "page_tree_revision"] {
            assert_eq!(last[field], first[field], "{field} moved between pages of one snapshot");
        }
        joined.extend(rows(&last));
    }
    (first, joined)
}

/// The phone's merge of a catch-up into the rows it joined: `changed` by id (new ones at the
/// end), `removed` dropped, `order` applied.
fn merge(joined: &mut Vec<Value>, catch_up: &Value) {
    assert_eq!(catch_up["delta"], json!(true), "{catch_up}");
    let removed = catch_up["removed"].as_array().unwrap().iter().filter_map(Value::as_u64);
    let removed = removed.collect::<HashSet<_>>();
    joined.retain(|row| !removed.contains(&row_id(row)));
    for row in catch_up["changed"].as_array().unwrap() {
        match joined.iter_mut().find(|held| row_id(held) == row_id(row)) {
            Some(held) => *held = row.clone(),
            None => joined.push(row.clone()),
        }
    }
    if let Some(order) = catch_up.get("order").and_then(Value::as_array) {
        let rank = order
            .iter()
            .enumerate()
            .map(|(rank, id)| (id.as_u64().unwrap(), rank))
            .collect::<HashMap<_, _>>();
        joined.sort_by_key(|row| rank.get(&row_id(row)).copied().unwrap_or(usize::MAX));
    }
}

fn by_id(rows: &[Value]) -> BTreeMap<u64, Value> {
    rows.iter().map(|row| (row_id(row), row.clone())).collect()
}

/// Adds, closes and moves workspaces between the pages: the joined pages are the Mac's list at
/// the first page, row for row with no gap and no repeat, and after the `since` catch-up they
/// are the Mac's list now.
#[test]
fn changes_between_pages_neither_skip_nor_repeat_a_row_and_the_catch_up_ends_current() {
    let (mux, ids) = session("snapshot-pages", 30);
    let (writer, _) = captured_writer();
    let at_snapshot = std::cell::RefCell::new(None);
    let mut added = Vec::new();
    let (first, joined) = read_snapshot(&mux, &writer, 4, |page| {
        if page == 0 {
            // The Mac at the snapshot, before anything below changes it.
            *at_snapshot.borrow_mut() = Some(mac_in_sidebar_order(&mux));
        }
        match page % 3 {
            0 => added.push(
                mux.create_empty_workspace(Some(format!("added {page}")), None, None)
                    .unwrap()
                    .workspace,
            ),
            1 => assert!(mux.close_workspace(ids[page])),
            _ => assert!(mux.move_workspace(ids[29 - page], 0)),
        }
        assert!(mux.rename_workspace(ids[20 + page % 5], format!("renamed {page}")));
    });
    let at_snapshot = at_snapshot.into_inner().unwrap();
    assert!(!added.is_empty());
    let joined_ids = joined.iter().map(row_id).collect::<Vec<_>>();
    let unique = joined_ids.iter().collect::<HashSet<_>>();
    assert_eq!(unique.len(), joined_ids.len(), "a row repeated: {joined_ids:?}");
    assert_eq!(joined, at_snapshot, "the joined pages are the Mac's list at the snapshot");
    assert_eq!(first["total"], json!(30));
    // The snapshot stays past its last page, for a reader that did not get it.
    assert!(writer.list_snapshots.holds());

    // The catch-up from the first page's cursor, as the phone sends it (with `limit`).
    let catch_up = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 100_000,
               "since": {"epoch": first["epoch"], "seq": first["seq"]}}),
    );
    // The catch-up says the revision the joined tree with it is at: nothing changed since, so it
    // is the daemon's revision now, and the phone's next `known` list is `unchanged`.
    assert_eq!(catch_up["tree_revision"], json!(mux.tree_revision()), "{catch_up}");
    let mut caught_up = joined;
    merge(&mut caught_up, &catch_up);
    let now = run(&mux, json!({"cmd": "list-workspaces"}));
    assert_eq!(by_id(&caught_up), by_id(&rows(&now)), "after the catch-up: the Mac now");
    // The pages are in sidebar order, and so is the catch-up's `order` (the whole tree is in
    // session order: the ring's own `order` never goes to a client that reads pages).
    assert_eq!(
        catch_up["order"],
        json!(mac_in_sidebar_order(&mux).iter().map(row_id).collect::<Vec<_>>()),
        "{catch_up}"
    );
    assert_eq!(
        caught_up.iter().map(row_id).collect::<Vec<_>>(),
        mac_in_sidebar_order(&mux).iter().map(row_id).collect::<Vec<_>>(),
        "the order the catch-up gave is the sidebar's, as the pages'"
    );
    mux.shutdown();
}

/// A catch-up after pages whose order did not change says no `order`, whatever else changed
/// (the ring would say one for a session-order change the sidebar does not show), on whichever
/// connection it is asked; one from a cursor no snapshot gave says the sidebar order.
#[test]
fn the_catch_up_says_an_order_only_when_it_is_not_the_pages_order() {
    let (mux, ids) = session("snapshot-catch-up-order", 12);
    let (writer, _) = captured_writer();
    let (first, joined) = read_snapshot(&mux, &writer, 4, |page| {
        assert!(mux.rename_workspace(ids[page], format!("renamed {page}")));
    });
    let since = json!({"epoch": first["epoch"], "seq": first["seq"]});
    let ask = json!({"cmd": "list-workspaces", "limit": 100_000, "since": since});
    let catch_up = run_on(&mux, &writer, ask.clone());
    assert_eq!(catch_up["delta"], json!(true), "{catch_up}");
    assert!(catch_up.get("order").is_none(), "renames move no row: {catch_up}");
    let mut held = joined;
    merge(&mut held, &catch_up);
    assert_eq!(held, mac_in_sidebar_order(&mux));

    // Another connection asks the catch-up of the same snapshot (the pages were read on a
    // channel of their own): no order either.
    let (other, _) = captured_writer();
    let elsewhere = run_on(&mux, &other, ask);
    assert!(elsewhere.get("order").is_none(), "the same snapshot's cursor: {elsewhere}");

    // A cursor no snapshot gave: the order comes with its catch-up.
    let later = json!({"epoch": first["epoch"], "seq": first["seq"].as_u64().unwrap() + 1});
    let unknown =
        run_on(&mux, &other, json!({"cmd": "list-workspaces", "limit": 100_000, "since": later}));
    assert_eq!(
        unknown["order"],
        json!(mac_in_sidebar_order(&mux).iter().map(row_id).collect::<Vec<_>>()),
        "{unknown}"
    );
    mux.shutdown();
}

/// A page that names a snapshot the daemon does not hold, one past its age, one the
/// connection's next read replaced: `snapshot_expired`, and a new read works.
#[test]
fn an_expired_or_unknown_snapshot_says_so_and_a_new_read_starts_clean() {
    let (mux, _) = session("snapshot-expired", 12);
    let (writer, _) = captured_writer();
    let page = |id: &Value| {
        run_on(
            &mux,
            &writer,
            json!({"cmd": "list-workspaces", "limit": 4, "after": 4, "snapshot": id}),
        )
    };
    let expired = json!({"snapshot_expired": true, "workspaces": [], "total": 0});
    let mut unknown = page(&json!("0123456789abcdef"));
    unknown.as_object_mut().unwrap().remove("lines_written_before_read");
    assert_eq!(unknown, expired);

    let first =
        run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}));
    let old = first["snapshot"].clone();
    // Past its age.
    writer.list_snapshots.age(SNAPSHOT_IDLE);
    assert_eq!(page(&old)["snapshot_expired"], json!(true));
    assert!(!writer.list_snapshots.holds(), "an expired snapshot is dropped");

    // A new read replaces the one before it.
    let replaced =
        run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}));
    let newer =
        run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}));
    assert_ne!(replaced["snapshot"], newer["snapshot"]);
    assert_eq!(page(&replaced["snapshot"])["snapshot_expired"], json!(true));

    // The phone starts again: every page; the read it replaced is gone.
    let (_, joined) = read_snapshot(&mux, &writer, 4, |_| {});
    assert_eq!(joined, mac_in_sidebar_order(&mux));
    let last_id = newer["snapshot"].clone();
    assert_eq!(page(&last_id)["snapshot_expired"], json!(true));

    // A closed connection's snapshot stays for the reader's next connection, until its age.
    run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}));
    assert!(writer.list_snapshots.holds());
    writer.close();
    assert!(writer.list_snapshots.holds());
    writer.list_snapshots.age(SNAPSHOT_IDLE);
    mux.shutdown();
}

/// A `since` with `limit` whose cursor the ring cannot answer is `since_stale`, never the
/// whole tree; without `limit` it is the whole tree, as before.
#[test]
fn a_stale_catch_up_cursor_is_since_stale_and_never_the_whole_tree() {
    let (mux, _) = session("snapshot-stale", 6);
    let stale = run(
        &mux,
        json!({"cmd": "list-workspaces", "limit": 100_000, "since": {"epoch": "", "seq": 0}}),
    );
    assert_eq!(stale["since_stale"], json!(true), "{stale}");
    assert_eq!(stale["workspaces"], json!([]));
    let whole = run(&mux, json!({"cmd": "list-workspaces", "since": {"epoch": "", "seq": 0}}));
    assert_eq!(rows(&whole).len(), 6);
    let epoch = whole["epoch"].clone();
    let future = run(
        &mux,
        json!({"cmd": "list-workspaces", "limit": 1, "since": {"epoch": epoch, "seq": 1_000_000}}),
    );
    assert_eq!(future["since_stale"], json!(true), "{future}");
    mux.shutdown();
}

/// Every page of a large snapshot stays within 64 KiB of rows plus one row, and under the 4 MiB
/// frame cap; the first page carries the cursor.
#[test]
fn snapshot_pages_stay_within_the_page_budget() {
    let mux = Mux::new_for_test("snapshot-budget", SurfaceOptions::default());
    for index in 0..240 {
        mux.new_workspace(
            Some(format!("Workspace {index}: a task an agent works on")),
            Some((80, 24)),
        )
        .unwrap();
    }
    let (writer, _) = captured_writer();
    let (first, joined) = read_snapshot(&mux, &writer, 100_000, |_| {});
    assert!(first["epoch"].is_string() && first["seq"].is_u64(), "{first}");
    assert_eq!(joined.len(), 240);
    let biggest = joined.iter().map(|row| row.to_string().len() + 1).max().unwrap();
    // Page by page again, measuring each reply.
    let mut reply = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 100_000, "snapshot": true}),
    );
    let id = reply["snapshot"].clone();
    let mut pages = 1;
    loop {
        let row_bytes: usize = rows(&reply).iter().map(|row| row.to_string().len() + 1).sum();
        let line = json!({"id": 1, "ok": true, "data": &reply}).to_string().len();
        assert!(row_bytes <= LIST_WORKSPACES_PAGE_BYTES + biggest, "{row_bytes} bytes of rows");
        assert!(line < 4 * 1024 * 1024, "{line} bytes");
        let Some(next) = reply.get("next").and_then(Value::as_u64) else { break };
        reply = run_on(
            &mux,
            &writer,
            json!({"cmd": "list-workspaces", "limit": 100_000, "after": next, "snapshot": id}),
        );
        pages += 1;
    }
    assert!(pages > 1, "the test's list takes more than one page");
    mux.shutdown();
}

/// A request without `snapshot` (an older client), or with `snapshot: false` or null, reads
/// exactly what it read before: no snapshot field, byte for byte the live page.
#[test]
fn a_request_without_snapshot_reads_byte_for_byte_as_before() {
    let (mux, _) = session("snapshot-absent", 9);
    let client = mux.local_test_client(0);
    for request in [
        json!({"cmd": "list-workspaces", "limit": 4}),
        json!({"cmd": "list-workspaces", "limit": 4, "snapshot": null}),
        json!({"cmd": "list-workspaces", "limit": 4, "snapshot": false}),
    ] {
        let listed = run(&mux, request.clone());
        let mut expected = list_workspaces_reply_first(
            &mux,
            4,
            0,
            None,
            tree_json::RowShape::Full,
            LIST_WORKSPACES_PAGE_BYTES,
        )
        .unwrap()
        .0;
        expected.set("lines_written_before_read", json!(0));
        assert_eq!(listed.to_string(), expected.to_string(), "{request}");
    }
    let page = run(&mux, json!({"cmd": "list-workspaces", "limit": 4, "after": 4}));
    let mut expected = list_workspaces_reply_first(
        &mux,
        4,
        4,
        None,
        tree_json::RowShape::Full,
        LIST_WORKSPACES_PAGE_BYTES,
    )
    .unwrap()
    .0;
    expected.set("lines_written_before_read", json!(0));
    assert_eq!(page.to_string(), expected.to_string());
    let whole = run(&mux, json!({"cmd": "list-workspaces"}));
    let mut expected = list_workspaces_reply(&mux).unwrap();
    expected.set("lines_written_before_read", json!(0));
    assert_eq!(whole.to_string(), expected.to_string());
    let _ = client;
    let identify = run(&mux, json!({"cmd": "identify"}));
    assert!(
        identify["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|capability| capability == LIST_WORKSPACES_SNAPSHOT_CAPABILITY),
        "{identify}"
    );
    mux.shutdown();
}

/// What a held snapshot costs at 1,500 workspaces and 3,500 tabs (off unless
/// CMUX_LIST_SNAPSHOT_MEMORY=1; Linux, from /proc/self/statm): the resident set before and
/// after holding N snapshots on N connections. Prints LIST-SNAPSHOT-MEMORY.
#[test]
fn list_snapshot_memory() {
    if std::env::var("CMUX_LIST_SNAPSHOT_MEMORY").ok().as_deref() != Some("1") {
        return;
    }
    fn resident() -> usize {
        let statm = std::fs::read_to_string("/proc/self/statm").unwrap();
        let pages: usize = statm.split_whitespace().nth(1).unwrap().parse().unwrap();
        pages * 4096
    }
    const HELD: usize = 20;
    // `CMUX_LIST_SNAPSHOT_WORKSPACES` (default 1,500), with a tab and a third more per workspace.
    let workspaces: usize = std::env::var("CMUX_LIST_SNAPSHOT_WORKSPACES")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(1_500);
    let mux = Mux::new_for_test("snapshot-memory", SurfaceOptions::default());
    for index in 0..workspaces {
        mux.new_workspace(
            Some(format!("Workspace {index}: a task an agent works on")),
            Some((80, 24)),
        )
        .unwrap();
    }
    let panes = mux.with_state(|state| {
        state
            .workspaces
            .iter()
            .filter_map(|ws| {
                ws.screens.first().and_then(|screen| screen.root.pane_ids_vec().first().copied())
            })
            .collect::<Vec<_>>()
    });
    for index in 0..workspaces * 4 / 3 {
        mux.new_tab_as(
            &crate::Actor::Daemon,
            Some(panes[index % panes.len()]),
            None,
            Some((80, 24)),
        )
        .unwrap();
    }
    let tabs = mux.with_state(|state| state.surfaces.len());
    // Warm: the delta ring's first read and the allocator's arenas.
    let warm = Arc::new(ListSnapshots::default());
    list_workspaces_snapshot_page(
        &mux,
        &warm,
        &SnapshotParam::Start(true),
        100_000,
        0,
        tree_json::RowShape::OmitEmpty,
        LIST_WORKSPACES_PAGE_BYTES,
    )
    .unwrap();
    warm.clear();
    let writers = (0..HELD).map(|_| Arc::new(ListSnapshots::default())).collect::<Vec<_>>();
    let before = resident();
    for held in &writers {
        list_workspaces_snapshot_page(
            &mux,
            held,
            &SnapshotParam::Start(true),
            100_000,
            0,
            tree_json::RowShape::OmitEmpty,
            LIST_WORKSPACES_PAGE_BYTES,
        )
        .unwrap();
        assert!(held.holds());
    }
    let after = resident();
    let each = after.saturating_sub(before) / HELD;
    eprintln!(
        "LIST-SNAPSHOT-MEMORY {workspaces} workspaces, {tabs} tabs: {HELD} held snapshots took {} bytes \
         resident, {each} bytes ({:.2} MiB) each",
        after.saturating_sub(before),
        each as f64 / (1024.0 * 1024.0)
    );
    for held in &writers {
        held.clear();
    }
    mux.shutdown();
}

/// A whole-tree reply to a connection that reads snapshot pages stays under the frame cap: past
/// it, `too_large` with no rows; under it, the tree as before. A connection that did not declare
/// the capability (the Mac app, the CLI, an older phone) is never capped.
#[test]
fn a_whole_tree_reply_past_the_cap_is_too_large_only_for_a_client_that_pages() {
    let (mux, _) = session("snapshot-whole-cap", 40);
    let whole = run(&mux, json!({"cmd": "list-workspaces"}));
    let bytes = whole.to_string().len();
    let capped = cmd_workspaces::cap_whole_list_reply_at(whole.clone(), bytes / 2);
    assert_eq!(capped["too_large"], json!(true), "{capped}");
    assert_eq!(capped["total"], json!(40));
    assert_eq!(capped["workspaces"], json!([]), "{capped}");
    assert!(capped.to_string().len() < 256);
    let fits = cmd_workspaces::cap_whole_list_reply_at(whole.clone(), bytes + 1);
    assert_eq!(fits, whole);
    const {
        assert!(
            cmd_workspaces::LIST_WORKSPACES_WHOLE_REPLY_BYTES < 4 * 1024 * 1024,
            "under the frame cap"
        );
    }

    // Dispatch: a capped connection's small whole tree, `known` and `since` forms pass as they are.
    let (writer, _) = captured_writer();
    writer.set_whole_list_capped(true);
    let listed = run_on(&mux, &writer, json!({"cmd": "list-workspaces"}));
    assert_eq!(rows(&listed).len(), 40);
    let since =
        run_on(&mux, &writer, json!({"cmd": "list-workspaces", "since": {"epoch": "", "seq": 0}}));
    assert_eq!(rows(&since).len(), 40);
    mux.shutdown();
}

/// `set-client-info` with `list-workspaces-snapshot-v1` caps the connection's whole-tree replies;
/// without it they are not capped.
#[test]
fn declaring_the_snapshot_capability_caps_the_connections_whole_tree() {
    let mux = Mux::new_for_test("snapshot-cap-declared", SurfaceOptions::default());
    for (capabilities, capped) in [
        (json!(["list-workspaces-slim-v1", LIST_WORKSPACES_SNAPSHOT_CAPABILITY]), true),
        (json!(["list-workspaces-slim-v1"]), false),
    ] {
        let (writer, _) = captured_writer();
        let client = mux.control_clients().register(ClientTransport::Unix, writer.clone());
        let command: Command = serde_json::from_value(json!({
            "cmd": "set-client-info", "name": "iPhone", "kind": "ios", "capabilities": capabilities,
        }))
        .unwrap();
        handle_command(&mux, client, command, &writer).unwrap();
        assert_eq!(writer.whole_list_capped(), capped, "{capabilities}");
    }
    mux.shutdown();
}

/// A connection that closes mid-read leaves its snapshot for the reader's next connection: the
/// pages named by the same id go on from `after` there and join into the tree as it was at the
/// first page, whatever changed meanwhile. Read to its end it still answers, until its age.
#[test]
fn a_snapshot_goes_on_from_the_same_page_on_a_new_connection() {
    let (mux, ids) = session("snapshot-resume", 20);
    let at_snapshot = mac_in_sidebar_order(&mux);
    let (first_writer, _) = captured_writer();
    let first = run_on(
        &mux,
        &first_writer,
        json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}),
    );
    let id = first["snapshot"].clone();
    let second = run_on(
        &mux,
        &first_writer,
        json!({"cmd": "list-workspaces", "limit": 4, "after": 4, "snapshot": id}),
    );
    let mut joined = rows(&first);
    joined.extend(rows(&second));
    // The channel is lost (a stalled relay, a network change) and the list changes under it.
    first_writer.close();
    assert!(mux.close_workspace(ids[12]));
    assert!(mux.rename_workspace(ids[15], "renamed".to_string()));

    let (next_writer, _) = captured_writer();
    let mut after = second["next"].as_u64();
    while let Some(next) = after {
        let page = run_on(
            &mux,
            &next_writer,
            json!({"cmd": "list-workspaces", "limit": 4, "after": next, "snapshot": id}),
        );
        assert_eq!(page.get("snapshot_expired"), None, "{page}");
        assert_eq!(page["snapshot"], id);
        assert_eq!(page["page_tree_revision"], first["page_tree_revision"]);
        joined.extend(rows(&page));
        after = page.get("next").and_then(Value::as_u64);
    }
    assert_eq!(joined, at_snapshot, "the pages of both connections are the list at the snapshot");
    assert!(first_writer.list_snapshots.holds(), "it stays past its last page");

    // The catch-up from the first page's cursor brings the joined tree to the Mac's now.
    let catch_up = run_on(
        &mux,
        &next_writer,
        json!({"cmd": "list-workspaces", "limit": 100_000,
               "since": {"epoch": first["epoch"], "seq": first["seq"]}}),
    );
    assert_eq!(catch_up["delta"], json!(true), "{catch_up}");
    assert_eq!(catch_up["removed"].as_array().map(Vec::len), Some(1), "{catch_up}");

    // Read to its end: the id still names it on any connection, until its age.
    let (third_writer, _) = captured_writer();
    let ask = json!({"cmd": "list-workspaces", "limit": 4, "after": 4, "snapshot": id});
    let again = run_on(&mux, &third_writer, ask.clone());
    assert_eq!(rows(&again), rows(&second), "{again}");
    first_writer.list_snapshots.age(SNAPSHOT_IDLE);
    assert_eq!(run_on(&mux, &third_writer, ask)["snapshot_expired"], json!(true));
    mux.shutdown();
}

/// A reader asks several pages at once, so the daemon serves the last page while earlier ones
/// are still on the wire. Its link drops before the last pages reach it: on its next connection
/// it asks the pages it did not get from the same snapshot, the last one included, and gets
/// them. Released on its last page, the snapshot was gone and the read started over from the
/// first page (two drop-every-30-s cells of the slow-link matrix, 2026-12-10).
#[test]
fn a_reader_that_lost_the_last_pages_reads_them_again_on_its_next_connection() {
    let (mux, _) = session("snapshot-last-page-lost", 20);
    let at_snapshot = mac_in_sidebar_order(&mux);
    let (first_writer, _) = captured_writer();
    let page = |writer: &MessageWriter, snapshot: &Value, after: usize| {
        run_on(
            &mux,
            writer,
            json!({"cmd": "list-workspaces", "limit": 4, "after": after, "snapshot": snapshot}),
        )
    };
    let first = page(&first_writer, &json!(true), 0);
    let id = first["snapshot"].clone();
    // The window: every later page asked at once and served, the last one too.
    let served = [4, 8, 12, 16].map(|after| page(&first_writer, &id, after));
    assert!(served[3].get("next").is_none(), "the daemon served the last page: {}", served[3]);
    // The reader got the first two pages; the link dropped under the other three.
    let mut joined = rows(&first);
    joined.extend(rows(&served[0]));
    first_writer.close();

    let (next_writer, _) = captured_writer();
    for after in [8, 12, 16] {
        let again = page(&next_writer, &id, after);
        assert_eq!(again.get("snapshot_expired"), None, "page after {after}: {again}");
        assert_eq!(again["page_tree_revision"], first["page_tree_revision"]);
        joined.extend(rows(&again));
    }
    assert_eq!(joined, at_snapshot, "the pages of both connections are the list at the snapshot");
    mux.shutdown();
}

/// More rows change while a snapshot's pages are read than the delta ring holds unpinned (256
/// ids): 300 on a list of 400, 2,000 on a list of 2,600, as renames, closes, creates and moves.
/// The reader's link drops mid-read and it finishes the pages on a new connection. The catch-up
/// from the first page's cursor is still a delta, and the pages with it are the Mac's list now:
/// no `since_stale`, no second read of the list. Unpinned, the batch left the ring at the
/// catch-up's own read and the phone read every page again.
#[test]
fn changes_past_the_ring_while_a_snapshot_is_held_still_end_in_a_catch_up() {
    for (count, changes) in [(400usize, 300usize), (2_600, 2_000)] {
        assert!(changes > crate::workspace_delta::WORKSPACE_DELTA_RING_IDS);
        let (mux, ids) = session(&format!("snapshot-held-deltas-{count}"), count);
        let at_snapshot = mac_in_sidebar_order_paged(&mux);
        let limit = count / 8;
        let page = |writer: &MessageWriter, snapshot: &Value, after: u64| {
            run_on(
                &mux,
                writer,
                json!({"cmd": "list-workspaces", "limit": limit, "after": after, "snapshot": snapshot}),
            )
        };
        let (first_writer, _) = captured_writer();
        let first = page(&first_writer, &json!(true), 0);
        let id = first["snapshot"].clone();
        let second = page(&first_writer, &id, first["next"].as_u64().unwrap());
        let mut joined = rows(&first);
        joined.extend(rows(&second));

        // The batch: half renames, a quarter closes, the rest creates, and a few far moves.
        let (renames, closes) = (changes / 2, changes / 4);
        let creates = changes - renames - closes;
        for (index, id) in ids.iter().take(renames).enumerate() {
            assert!(mux.rename_workspace(*id, format!("renamed {index}")));
        }
        for id in ids.iter().rev().take(closes) {
            assert!(mux.close_workspace(*id));
        }
        for index in 0..creates {
            mux.create_empty_workspace(Some(format!("made {index}")), None, None).unwrap();
        }
        for id in ids.iter().skip(renames).take(20) {
            assert!(mux.move_workspace(*id, 0));
        }

        // The link drops; the reader goes on from its next page on a new connection.
        first_writer.close();
        let (next_writer, _) = captured_writer();
        let mut after = second.get("next").and_then(Value::as_u64);
        while let Some(next) = after {
            let more = page(&next_writer, &id, next);
            assert_eq!(more.get("snapshot_expired"), None, "{count}: {more}");
            joined.extend(rows(&more));
            after = more.get("next").and_then(Value::as_u64);
        }
        assert_eq!(joined, at_snapshot, "{count}: the pages are the list at the snapshot");

        let catch_up = run_on(
            &mux,
            &next_writer,
            json!({"cmd": "list-workspaces", "limit": 100_000,
                   "since": {"epoch": first["epoch"], "seq": first["seq"]}}),
        );
        assert_ne!(catch_up["since_stale"], json!(true), "{count} rows, {changes} changes");
        let sent = catch_up["changed"].as_array().map_or(0, Vec::len)
            + catch_up["removed"].as_array().map_or(0, Vec::len);
        assert!(sent >= changes, "{count}: the catch-up carries the batch: {sent} of {changes}");
        merge(&mut joined, &catch_up);
        assert_eq!(
            joined,
            mac_in_sidebar_order_paged(&mux),
            "{count}: after the catch-up: the Mac now"
        );
        assert_eq!(catch_up["tree_revision"], json!(mux.tree_revision()));
        eprintln!(
            "LIST-HELD-DELTAS {count} rows, {changes} changes: catch-up {} changed + {} removed, {} bytes; ring holds {} ids",
            catch_up["changed"].as_array().map_or(0, Vec::len),
            catch_up["removed"].as_array().map_or(0, Vec::len),
            catch_up.to_string().len(),
            mux.workspace_delta.held_and_pins().0,
        );
        first_writer.list_snapshots.clear();
        mux.shutdown();
    }
}

/// The cursor a snapshot's first page gives is the tree as the snapshot copies it, not the
/// ring's last read: on a Mac where 300 rows changed since anyone listed it, the catch-up after
/// the pages is an empty delta. From the ring's last read it carried those 300 rows again, past
/// the ring, so it was `since_stale` and the phone read its list twice.
#[test]
fn the_snapshots_cursor_is_the_tree_at_the_snapshot_not_the_rings_last_read() {
    let (mux, ids) = session("snapshot-fresh-cursor", 320);
    // Someone listed the Mac once (the ring read its tree), then it changed with nobody reading.
    run(&mux, json!({"cmd": "list-workspaces", "since": {"epoch": "", "seq": 0}}));
    for (index, id) in ids.iter().take(300).enumerate() {
        assert!(mux.rename_workspace(*id, format!("renamed {index}")));
    }
    let (writer, _) = captured_writer();
    let (first, joined) = read_snapshot(&mux, &writer, 64, |_| {});
    assert_eq!(joined, mac_in_sidebar_order_paged(&mux));
    let catch_up = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 100_000,
               "since": {"epoch": first["epoch"], "seq": first["seq"]}}),
    );
    assert_eq!(catch_up["delta"], json!(true), "{catch_up}");
    assert_eq!(catch_up["changed"], json!([]), "nothing changed after the snapshot");
    assert_eq!(catch_up["removed"], json!([]));
    mux.shutdown();
}

/// A snapshot pins the delta ring only while it is held: released (a new read on its
/// connection, its age, more snapshots than are held), its pin goes with it.
#[test]
fn a_snapshots_pin_on_the_delta_ring_goes_with_the_snapshot() {
    let (mux, _) = session("snapshot-pin-released", 12);
    let pins = || mux.workspace_delta.held_and_pins().1;
    let start = |writer: &MessageWriter| {
        run_on(&mux, writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}))
            ["snapshot"]
            .clone()
    };
    assert_eq!(pins(), 0);
    let (writer, _) = captured_writer();
    start(&writer);
    assert_eq!(pins(), 1);
    // The connection's next read replaces its snapshot: one pin, not two.
    let current = start(&writer);
    assert_eq!(pins(), 1);
    // Past its age, at the next page that names it.
    writer.list_snapshots.age(SNAPSHOT_IDLE);
    let page = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 4, "after": 4, "snapshot": current}),
    );
    assert_eq!(page["snapshot_expired"], json!(true));
    assert_eq!(pins(), 0, "no snapshot held, no pin");
    // More readers than snapshots held: as many pins as snapshots.
    let writers = (0..=HELD_SNAPSHOTS).map(|_| captured_writer().0).collect::<Vec<_>>();
    for writer in &writers {
        start(writer);
    }
    assert_eq!(pins(), HELD_SNAPSHOTS);
    for writer in &writers {
        writer.list_snapshots.clear();
    }
    assert_eq!(pins(), 0);
    mux.shutdown();
}

/// A catch-up longer than its byte bound is `since_stale` (the phone reads the list again as
/// pages), never one reply near the frame cap; within the bound it is the delta.
#[test]
fn a_catch_up_past_its_byte_bound_is_since_stale() {
    use crate::server::list_workspaces_delta::{
        CATCH_UP_REPLY_BYTES, list_workspaces_reply_delta_within,
    };
    let (mux, ids) = session("snapshot-catch-up-bound", 40);
    let (writer, _) = captured_writer();
    let first =
        run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}));
    for (index, id) in ids.iter().enumerate() {
        assert!(mux.rename_workspace(*id, format!("renamed {index} {}", "long ".repeat(40))));
    }
    let since: DeltaCursor =
        serde_json::from_value(json!({"epoch": first["epoch"], "seq": first["seq"]})).unwrap();
    let ask = |bytes: usize| {
        list_workspaces_reply_delta_within(
            &mux,
            &since,
            true,
            tree_json::RowShape::default(),
            Some(mux.tree_revision()),
            bytes,
        )
        .unwrap()
    };
    let small = ask(4 * 1024);
    assert_eq!(small["since_stale"], json!(true), "{small}");
    assert_eq!(small["workspaces"], json!([]));
    assert!(small["epoch"].is_string() && small["seq"].is_u64(), "{small}");
    let whole = ask(CATCH_UP_REPLY_BYTES);
    assert_eq!(whole["delta"], json!(true));
    assert_eq!(whole["changed"].as_array().map(Vec::len), Some(40));
    writer.list_snapshots.clear();
    mux.shutdown();
}

/// The pages of one snapshot read on another live connection (the phone's list channel, beside
/// the one that subscribed), a snapshot past its age on a new connection, and more snapshots
/// than the daemon holds: the oldest is gone, the newest is read.
#[test]
fn a_snapshot_is_read_by_its_id_on_any_connection_until_it_expires() {
    let (mux, _) = session("snapshot-by-id", 12);
    let start = |writer: &MessageWriter| {
        run_on(&mux, writer, json!({"cmd": "list-workspaces", "limit": 4, "snapshot": true}))
            ["snapshot"]
            .clone()
    };
    let page = |id: &Value| {
        let (writer, _) = captured_writer();
        run_on(
            &mux,
            &writer,
            json!({"cmd": "list-workspaces", "limit": 4, "after": 4, "snapshot": id}),
        )
    };
    // Two live connections: the one that took it, and one that reads its pages.
    let (owner, _) = captured_writer();
    let id = start(&owner);
    let other = page(&id);
    assert_eq!(other["snapshot"], id, "{other}");
    assert_eq!(rows(&other).len(), 4);
    let own = run_on(
        &mux,
        &owner,
        json!({"cmd": "list-workspaces", "limit": 4, "after": 4, "snapshot": id}),
    );
    assert_eq!(rows(&own), rows(&other), "one copy, whichever connection asks");

    // Past its age: gone for every connection.
    owner.list_snapshots.age(SNAPSHOT_IDLE);
    assert_eq!(page(&id)["snapshot_expired"], json!(true));
    assert!(!owner.list_snapshots.holds());

    // More readers than snapshots held: the oldest goes for the newest.
    let mut taken = Vec::new();
    for _ in 0..=HELD_SNAPSHOTS {
        let (writer, _) = captured_writer();
        taken.push(start(&writer));
    }
    assert_eq!(page(&taken[0])["snapshot_expired"], json!(true));
    let newest = page(taken.last().unwrap());
    assert_eq!(newest.get("snapshot_expired"), None, "{newest}");
    assert_eq!(rows(&newest).len(), 4);
    mux.shutdown();
}

#[path = "list_workspaces_snapshot_matrix_tests.rs"]
mod list_workspaces_snapshot_matrix_tests;
