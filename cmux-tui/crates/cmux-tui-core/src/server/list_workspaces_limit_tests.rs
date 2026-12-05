//! `list-workspaces-limit-v1` (hq#8813): `limit: N` returns the first N
//! workspaces in sidebar order and `total`, so a phone draws its first screen
//! from a god session as fast as from a small one.

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

fn run(mux: &Arc<Mux>, request: Value) -> Value {
    let command: Command = serde_json::from_value(request).unwrap();
    let (writer, _) = captured_writer();
    handle_command(mux, mux.local_test_client(0), command, &writer).unwrap()
}

/// The workspace ids in sidebar order, as `workspace.list {order: "personal"}` lists them.
fn sidebar_ids(mux: &Arc<Mux>) -> Vec<String> {
    let envelope = json!({"protocol":"cmux.protocol/2","type":"request","id":"list",
                          "operation":"workspace.list",
                          "params":{"machine":"current","session":"current","order":"personal"}});
    let response =
        crate::resource_router::handle_resource_message(mux, &envelope.to_string()).unwrap();
    assert_eq!(response["ok"], true, "{response}");
    response["result"]
        .as_array()
        .unwrap()
        .iter()
        .map(|workspace| workspace["id"].as_str().unwrap().to_string())
        .collect()
}

fn ids(reply: &Value) -> Vec<String> {
    reply["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .map(|workspace| workspace["resource_id"].as_str().unwrap().to_string())
        .collect()
}

fn five_workspaces(session: &str) -> Arc<Mux> {
    let mux = Mux::new_for_test(session, SurfaceOptions::default());
    for index in 0..5 {
        mux.create_empty_workspace(Some(format!("w{index}")), None, None).unwrap();
    }
    mux
}

#[test]
fn a_limit_lists_the_first_workspaces_in_sidebar_order_with_the_total() {
    let mux = five_workspaces("limit-first");
    let sidebar = sidebar_ids(&mux);
    assert_eq!(sidebar.len(), 5);
    let first = run(&mux, json!({"cmd": "list-workspaces", "limit": 2}));
    assert_eq!(first["total"], json!(5), "{first}");
    assert_eq!(ids(&first), sidebar[..2].to_vec());
    for field in ["registry_id", "generation", "workspace_revision", "pane_revision"] {
        assert!(!first[field].is_null(), "{field}: {first}");
    }
    // A row is the row the whole tree has.
    let whole = run(&mux, json!({"cmd": "list-workspaces"}));
    let row = whole["workspaces"]
        .as_array()
        .unwrap()
        .iter()
        .find(|workspace| workspace["resource_id"] == json!(sidebar[0]))
        .unwrap();
    assert_eq!(&first["workspaces"][0], row);
    assert_eq!(run(&mux, json!({"cmd": "list-workspaces", "limit": 0}))["workspaces"], json!([]));
    mux.shutdown();
}

#[test]
fn a_part_of_the_tree_gives_no_revision_to_hold_and_a_whole_one_does() {
    let mux = five_workspaces("limit-known");
    let part = run(&mux, json!({"cmd": "list-workspaces", "known": {}, "limit": 2}));
    assert_eq!(part["workspaces"].as_array().unwrap().len(), 2);
    assert!(part.get("tree_revision").is_none(), "a part handed out a revision: {part}");

    let whole = run(&mux, json!({"cmd": "list-workspaces", "known": {}, "limit": 50}));
    assert_eq!(whole["workspaces"].as_array().unwrap().len(), 5);
    assert_eq!(whole["total"], json!(5));
    let revision = whole["tree_revision"].clone();
    assert!(revision.is_string(), "a whole list under the limit has a revision: {whole}");

    // The phone that holds the whole tree asks with its first-screen limit: unchanged.
    let known = json!({
        "registry_id": whole["registry_id"], "generation": whole["generation"],
        "workspace_revision": whole["workspace_revision"], "pane_revision": whole["pane_revision"],
        "terminal_revision": whole["terminal_revision"], "tree_revision": revision,
    });
    let again = run(&mux, json!({"cmd": "list-workspaces", "known": known, "limit": 2}));
    assert_eq!(again["unchanged"], json!(true), "{again}");
    mux.shutdown();
}

/// `list-workspaces-page-v1`: `after` and `next` walk the sidebar order page by page, each
/// row once, and the last page has no `next`.
#[test]
fn after_and_next_walk_every_workspace_once_in_sidebar_order() {
    let mux = five_workspaces("limit-after");
    let sidebar = sidebar_ids(&mux);
    let mut seen = Vec::new();
    let mut after = 0;
    let mut pages = 0;
    loop {
        let page = run(&mux, json!({"cmd": "list-workspaces", "limit": 2, "after": after}));
        assert_eq!(page["total"], json!(5), "{page}");
        seen.extend(ids(&page));
        pages += 1;
        match page.get("next").and_then(Value::as_u64) {
            Some(next) => after = next as usize,
            None => break,
        }
    }
    assert_eq!(pages, 3);
    assert_eq!(seen, sidebar);
    // A page past the end is empty, with the total and no `next`.
    let past = run(&mux, json!({"cmd": "list-workspaces", "limit": 2, "after": 9}));
    assert_eq!(past["workspaces"], json!([]), "{past}");
    assert!(past.get("next").is_none(), "{past}");
    // A later page is never a whole tree to hold.
    let later = run(&mux, json!({"cmd": "list-workspaces", "known": {}, "limit": 50, "after": 1}));
    assert!(later.get("tree_revision").is_none(), "{later}");
    // `after` without `limit` changes nothing: the whole tree, as before.
    let whole = run(&mux, json!({"cmd": "list-workspaces", "after": 3}));
    assert_eq!(whole["workspaces"].as_array().unwrap().len(), 5);
    assert!(whole.get("next").is_none() && whole.get("total").is_none(), "{whole}");
    mux.shutdown();
}

/// The phone's read of a tree too large for one page: the first page with `known`, the rest
/// with `after`. Returns the pages.
fn read_pages(mux: &Arc<Mux>, known: &Value, limit: usize) -> Vec<Value> {
    let first = run(mux, json!({"cmd": "list-workspaces", "known": known, "limit": limit}));
    let mut pages = vec![first];
    while let Some(next) = pages.last().and_then(|page| page.get("next")).and_then(Value::as_u64) {
        pages.push(run(mux, json!({"cmd": "list-workspaces", "limit": limit, "after": next})));
    }
    pages
}

/// What a client keeps of a tree it joined from pages, to send back as `known`: the first
/// page's identity and counters, and the revision every page named.
fn known_of_pages(pages: &[Value]) -> Value {
    let first = &pages[0];
    json!({
        "registry_id": first["registry_id"], "generation": first["generation"],
        "workspace_revision": first["workspace_revision"], "pane_revision": first["pane_revision"],
        "terminal_revision": first["terminal_revision"],
        "tree_revision": first["page_tree_revision"],
    })
}

/// Every page of a tree that does not change names one `page_tree_revision`, the
/// `tree_revision` a whole reply gives, so the tree a client joins from the pages is one it
/// holds: its next list is `unchanged`, not every page again.
#[test]
fn every_page_of_a_still_tree_names_the_revision_a_whole_reply_gives() {
    let mux = five_workspaces("page-revision");
    let pages = read_pages(&mux, &json!({}), 2);
    assert_eq!(pages.len(), 3);
    let revision = pages[0]["page_tree_revision"].clone();
    assert!(revision.is_string(), "the first page names no revision: {}", pages[0]);
    for page in &pages {
        assert_eq!(page["page_tree_revision"], revision, "{page}");
        // A part alone is still not a tree to hold.
        assert!(page.get("tree_revision").is_none(), "a part handed out a revision: {page}");
        // Every field a `known` is compared by is on each page.
        for field in [
            "registry_id",
            "generation",
            "workspace_revision",
            "pane_revision",
            "terminal_revision",
        ] {
            assert!(!page[field].is_null(), "{field}: {page}");
        }
    }
    // The first page without `known`, and a later one with it, name the same revision.
    let plain = run(&mux, json!({"cmd": "list-workspaces", "limit": 2}));
    assert_eq!(plain["page_tree_revision"], revision, "{plain}");
    let later = run(&mux, json!({"cmd": "list-workspaces", "known": {}, "limit": 2, "after": 2}));
    assert_eq!(later["page_tree_revision"], revision, "{later}");
    assert!(later.get("tree_revision").is_none(), "{later}");

    // It is the revision of the whole tree, with and without `limit`.
    let whole = run(&mux, json!({"cmd": "list-workspaces", "known": {}}));
    assert_eq!(whole["tree_revision"], revision, "{whole}");
    let under = run(&mux, json!({"cmd": "list-workspaces", "known": {}, "limit": 50}));
    assert_eq!(under["tree_revision"], revision, "{under}");
    // A whole reply is the reply from before the field.
    assert!(under.get("page_tree_revision").is_none(), "{under}");
    let under = run(&mux, json!({"cmd": "list-workspaces", "limit": 50}));
    assert!(under.get("page_tree_revision").is_none(), "{under}");
    assert!(under.get("tree_revision").is_none(), "{under}");

    // The joined tree is held: the next list, paged or whole, is `unchanged`.
    let known = known_of_pages(&pages);
    for request in [
        json!({"cmd": "list-workspaces", "known": known, "limit": 2}),
        json!({"cmd": "list-workspaces", "known": known}),
    ] {
        let again = run(&mux, request);
        assert_eq!(again["unchanged"], json!(true), "{again}");
        assert_eq!(again["tree_revision"], revision, "{again}");
    }
    mux.shutdown();
}

/// Every key a `limit` reply writes beside its rows is a field the SDK schema's `Tree`
/// declares, as a string where it is a revision: `Tree` is closed, and a typed SDK refuses a
/// reply with a key its schema does not name (tree_schema_tests.rs walks the rows).
#[test]
fn a_page_writes_only_what_the_sdk_schema_declares_of_a_tree() {
    let schema: Value =
        serde_json::from_str(include_str!("../../../../spec/sdk-schema.json")).unwrap();
    let tree = &schema["types"]["Tree"];
    assert_eq!(tree["additional_properties"], json!(false), "Tree is no longer closed");
    let fields = tree["fields"].as_object().unwrap();
    let mux = five_workspaces("page-schema");
    let held = known_of_pages(&read_pages(&mux, &json!({}), 2));
    for request in [
        json!({"cmd": "list-workspaces", "limit": 2}),
        json!({"cmd": "list-workspaces", "limit": 2, "after": 4}),
        json!({"cmd": "list-workspaces", "limit": 50}),
        json!({"cmd": "list-workspaces", "known": {}, "limit": 2}),
        json!({"cmd": "list-workspaces", "known": {}, "limit": 2, "after": 2}),
        json!({"cmd": "list-workspaces", "known": {}, "limit": 50}),
        json!({"cmd": "list-workspaces", "known": held, "limit": 2}),
    ] {
        let reply = run(&mux, request.clone());
        for (key, value) in reply.as_object().unwrap() {
            let field = fields.get(key).unwrap_or_else(|| {
                panic!("{request} wrote `{key}`, which cmux-tui/spec/sdk-schema.json `Tree` lacks")
            });
            assert!(!value.is_null() || field["nullable"] == json!(true), "{request}: null {key}");
        }
    }
    let page = run(&mux, json!({"cmd": "list-workspaces", "limit": 2}));
    let declared = &fields["page_tree_revision"];
    assert_eq!(declared["type"], json!({"kind": "scalar", "name": "string"}), "{declared}");
    assert_eq!(declared["presence"], json!("optional"), "{declared}");
    assert!(page["page_tree_revision"].is_string(), "{page}");
    mux.shutdown();
}

/// A change between two pages moves the revision the later page names, so a client never
/// holds a tree joined from pages of two revisions; and a tree it held from before the
/// change is read again, never `unchanged`.
#[test]
fn a_change_between_two_pages_moves_the_revision_the_next_page_names() {
    let mux = five_workspaces("page-revision-change");
    let held = read_pages(&mux, &json!({}), 2);
    let held_known = known_of_pages(&held);

    let first = run(&mux, json!({"cmd": "list-workspaces", "known": {}, "limit": 2}));
    let before = first["page_tree_revision"].clone();
    assert!(before.is_string(), "{first}");
    // A tab title moves no workspace, pane or terminal revision: only the tree's.
    mux.emit(MuxEvent::terminal_title(9_001, Arc::from("vim")));
    let second = run(&mux, json!({"cmd": "list-workspaces", "limit": 2, "after": first["next"]}));
    assert!(second["page_tree_revision"].is_string(), "{second}");
    assert_ne!(second["page_tree_revision"], before, "the change left the revision: {second}");
    for field in ["workspace_revision", "pane_revision", "terminal_revision"] {
        assert_eq!(second[field], first[field], "{field}");
    }

    // The tree held from before the change is read again.
    assert_eq!(held_known["tree_revision"], before);
    let again = run(&mux, json!({"cmd": "list-workspaces", "known": held_known, "limit": 2}));
    assert!(again.get("unchanged").is_none(), "a changed tree was kept: {again}");
    assert_eq!(again["page_tree_revision"], second["page_tree_revision"], "{again}");
    // Read again with nothing changing, the pages agree and the tree is held.
    let pages = read_pages(&mux, &held_known, 2);
    assert_eq!(pages.len(), 3);
    for page in &pages {
        assert_eq!(page["page_tree_revision"], second["page_tree_revision"], "{page}");
    }
    let known = known_of_pages(&pages);
    let again = run(&mux, json!({"cmd": "list-workspaces", "known": known, "limit": 2}));
    assert_eq!(again["unchanged"], json!(true), "{again}");
    mux.shutdown();
}

/// A `limit` page stops at `LIST_WORKSPACES_PAGE_BYTES` of rows, whatever `limit` asks, so the
/// phone's first window costs the same at any number of workspaces; `next` reads on.
#[test]
fn a_limit_page_stops_at_its_byte_budget_and_says_where_the_rest_starts() {
    let mux = Mux::new_for_test("limit-budget", SurfaceOptions::default());
    let count = 300;
    for index in 0..count {
        mux.create_empty_workspace(
            Some(format!("workspace {index} {}", "x".repeat(200))),
            None,
            None,
        )
        .unwrap();
    }
    let page = run(&mux, json!({"cmd": "list-workspaces", "limit": 10_000}));
    let rows = page["workspaces"].as_array().unwrap();
    let row_bytes: usize = rows.iter().map(|row| row.to_string().len() + 1).sum();
    assert!(rows.len() < count, "the page held all {count} rows ({row_bytes} bytes)");
    assert!(!rows.is_empty());
    assert!(row_bytes <= LIST_WORKSPACES_PAGE_BYTES, "{row_bytes} bytes of rows");
    assert_eq!(page["total"], json!(count));
    assert_eq!(page["next"], json!(rows.len()), "{}", page["next"]);
    // Walking `next` reads every workspace once, in sidebar order.
    let sidebar = sidebar_ids(&mux);
    let mut seen = ids(&page);
    let mut after = rows.len();
    while after < count {
        let next = run(&mux, json!({"cmd": "list-workspaces", "limit": 10_000, "after": after}));
        let got = ids(&next);
        assert!(!got.is_empty());
        after += got.len();
        seen.extend(got);
    }
    assert_eq!(seen, sidebar);
    mux.shutdown();
}

#[test]
fn paging_is_advertised() {
    let mux = Mux::new_for_test("page-capability", SurfaceOptions::default());
    let identify = run(&mux, json!({"cmd": "identify"}));
    let capabilities = identify["capabilities"].as_array().unwrap();
    for capability in [LIST_WORKSPACES_LIMIT_CAPABILITY, LIST_WORKSPACES_PAGE_CAPABILITY] {
        assert!(capabilities.iter().any(|value| value == capability), "{capability}: {identify}");
    }
    mux.shutdown();
}

/// The phone's first window costs the same at 10, 100 and 1,000 workspaces (the bench's rows:
/// one `/bin/cat` terminal per workspace), while the whole tree grows with them. Prints the
/// bytes and daemon time of each reply for the PR's before/after table.
#[test]
fn the_first_window_costs_the_same_at_every_scale() {
    let mux = Mux::new_for_test("first-window-scale", SurfaceOptions::default());
    let mut have = 0;
    let mut window_bytes = Vec::new();
    let mut whole_bytes = Vec::new();
    for scale in [10, 100, 1_000] {
        for index in have..scale {
            run(
                &mux,
                json!({"cmd": "run", "argv": ["/bin/cat"], "name": format!("open-path-{index}"),
                       "new_workspace": true}),
            );
        }
        have = scale;
        let timed = |request: Value| {
            let mut best = (usize::MAX, f64::MAX);
            for _ in 0..5 {
                let started = Instant::now();
                let reply = run(&mux, request.clone());
                let ms = started.elapsed().as_secs_f64() * 1000.0;
                best = (reply.to_string().len(), best.1.min(ms));
            }
            best
        };
        let (whole, whole_ms) = timed(json!({"cmd": "list-workspaces"}));
        let (window, window_ms) = timed(json!({"cmd": "list-workspaces", "limit": 40}));
        println!(
            "FIRST-WINDOW scale={scale} whole_bytes={whole} whole_ms={whole_ms:.2} \
             window_bytes={window} window_ms={window_ms:.2}"
        );
        whole_bytes.push(whole);
        window_bytes.push(window);
    }
    assert!(whole_bytes[2] > whole_bytes[1] * 5, "whole tree: {whole_bytes:?}");
    // Past the window only `total`'s digits (and a few longer ids) may grow it.
    assert!(
        window_bytes[2] <= window_bytes[1] + window_bytes[1] / 50,
        "first window: {window_bytes:?}"
    );
    mux.shutdown();
}
