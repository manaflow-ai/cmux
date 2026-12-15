//! `list-workspaces-page-bytes-v1`: `page_bytes` on a `limit` page is the page's budget of row
//! bytes, kept within 64 KiB and 1 MiB; pages of different budgets join into the list with no
//! gap and no repeat, from the live list and from a snapshot; a request without it reads as
//! before.

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;

fn run_on(mux: &Arc<Mux>, writer: &MessageWriter, request: Value) -> Value {
    let command: Command = serde_json::from_value(request).unwrap();
    handle_command(mux, mux.local_test_client(0), command, writer).unwrap()
}

fn run(mux: &Arc<Mux>, request: Value) -> Value {
    let (writer, _) = captured_writer();
    run_on(mux, &writer, request)
}

/// A session of `count` workspaces whose rows are about `name_bytes` each and more.
fn session(name: &str, count: usize, name_bytes: usize) -> Arc<Mux> {
    let mux = Mux::new_for_test(name, SurfaceOptions::default());
    for index in 0..count {
        mux.create_empty_workspace(
            Some(format!("workspace {index} {}", "x".repeat(name_bytes))),
            None,
            None,
        )
        .unwrap();
    }
    mux
}

fn rows(reply: &Value) -> &Vec<Value> {
    reply["workspaces"].as_array().unwrap()
}

fn row_bytes(reply: &Value) -> usize {
    rows(reply).iter().map(|row| row.to_string().len() + 1).sum()
}

fn ids(reply: &Value) -> Vec<u64> {
    rows(reply).iter().map(|row| row["id"].as_u64().unwrap()).collect()
}

/// The whole list read as pages, the first with `first` and each later one with `rest` added to
/// its request: every page's reply, in order.
fn read(mux: &Arc<Mux>, writer: &MessageWriter, first: Value, rest: Value) -> Vec<Value> {
    let with = |mut request: Value, more: &Value| {
        for (key, value) in more.as_object().unwrap() {
            request[key] = value.clone();
        }
        request
    };
    let mut pages = vec![run_on(
        mux,
        writer,
        with(json!({"cmd": "list-workspaces", "limit": 100_000}), &first),
    )];
    while let Some(next) = pages.last().and_then(|page| page.get("next")).and_then(Value::as_u64) {
        let mut request = json!({"cmd": "list-workspaces", "limit": 100_000, "after": next});
        if let Some(snapshot) = pages[0].get("snapshot") {
            request["snapshot"] = snapshot.clone();
        }
        pages.push(run_on(mux, writer, with(request, &rest)));
        assert!(pages.len() < 10_000, "the pages did not end");
    }
    pages
}

#[test]
fn a_page_budget_stays_within_the_daemons_bounds() {
    assert_eq!(page_budget(None), LIST_WORKSPACES_PAGE_BYTES);
    assert_eq!(page_budget(Some(0)), LIST_WORKSPACES_PAGE_BYTES);
    assert_eq!(page_budget(Some(LIST_WORKSPACES_PAGE_BYTES - 1)), LIST_WORKSPACES_PAGE_BYTES);
    assert_eq!(page_budget(Some(200_000)), 200_000);
    assert_eq!(page_budget(Some(LIST_WORKSPACES_MAX_PAGE_BYTES)), LIST_WORKSPACES_MAX_PAGE_BYTES);
    assert_eq!(page_budget(Some(usize::MAX)), LIST_WORKSPACES_MAX_PAGE_BYTES);
    // The largest page, with a row past its budget and the reply's other fields, is far under
    // the 4 MiB frame.
    const { assert!(LIST_WORKSPACES_MAX_PAGE_BYTES <= 1024 * 1024) };
}

#[test]
fn page_bytes_is_advertised() {
    let mux = Mux::new_for_test("page-bytes-capability", SurfaceOptions::default());
    let identify = run(&mux, json!({"cmd": "identify"}));
    let capabilities = identify["capabilities"].as_array().unwrap();
    assert!(
        capabilities.iter().any(|value| value == LIST_WORKSPACES_PAGE_BYTES_CAPABILITY),
        "{identify}"
    );
    mux.shutdown();
}

/// A page with `page_bytes` holds that many bytes of rows at most (never fewer rows than the
/// default page), and says where the rest starts.
#[test]
fn a_page_with_page_bytes_stops_at_that_budget() {
    let mux = session("page-bytes-budget", 400, 1_000);
    let default = run(&mux, json!({"cmd": "list-workspaces", "limit": 100_000}));
    assert!(row_bytes(&default) <= LIST_WORKSPACES_PAGE_BYTES);
    let biggest = rows(&default).iter().map(|row| row.to_string().len() + 1).max().unwrap();
    let asked = 256 * 1024;
    let page = run(&mux, json!({"cmd": "list-workspaces", "limit": 100_000, "page_bytes": asked}));
    let bytes = row_bytes(&page);
    assert!(bytes <= asked, "{bytes} bytes of rows");
    assert!(bytes + biggest + 64 > asked, "the page stopped {} bytes short", asked - bytes);
    assert!(rows(&page).len() > rows(&default).len() * 3);
    assert_eq!(page["total"], json!(400));
    assert_eq!(page["next"], json!(rows(&page).len()));
    // A later page: the same budget from where it starts.
    let after = rows(&default).len();
    let later = run(
        &mux,
        json!({"cmd": "list-workspaces", "limit": 100_000, "after": after, "page_bytes": asked}),
    );
    assert!(row_bytes(&later) <= asked && row_bytes(&later) + biggest + 64 > asked);
    assert_eq!(later["next"], json!(after + rows(&later).len()));
    // `limit` still ends a page first.
    let few = run(&mux, json!({"cmd": "list-workspaces", "limit": 3, "page_bytes": asked}));
    assert_eq!(rows(&few).len(), 3);
    mux.shutdown();
}

/// A budget under the default reads the default page, and one over the cap reads the cap.
#[test]
fn page_bytes_past_a_bound_reads_the_bound() {
    let mux = session("page-bytes-bounds", 700, 2_000);
    let default = run(&mux, json!({"cmd": "list-workspaces", "limit": 100_000}));
    for small in [0, 1, 1024, LIST_WORKSPACES_PAGE_BYTES] {
        let page =
            run(&mux, json!({"cmd": "list-workspaces", "limit": 100_000, "page_bytes": small}));
        assert_eq!(page.to_string(), default.to_string(), "page_bytes {small}");
    }
    let biggest = rows(&default).iter().map(|row| row.to_string().len() + 1).max().unwrap();
    for large in [LIST_WORKSPACES_MAX_PAGE_BYTES as u64, 64 * 1024 * 1024, u64::MAX] {
        let page =
            run(&mux, json!({"cmd": "list-workspaces", "limit": 100_000, "page_bytes": large}));
        let bytes = row_bytes(&page);
        assert!(bytes <= LIST_WORKSPACES_MAX_PAGE_BYTES, "page_bytes {large}: {bytes} bytes");
        assert!(
            bytes + biggest + 64 > LIST_WORKSPACES_MAX_PAGE_BYTES,
            "page_bytes {large}: {bytes}"
        );
        assert!(page["next"].is_u64(), "the test's list is longer than the largest page");
        let line = json!({"id": 1, "ok": true, "data": &page}).to_string().len();
        assert!(line < 2 * 1024 * 1024, "{line} bytes");
    }
    mux.shutdown();
}

/// The phone's read: a first page of the default size, then larger ones. From the live list and
/// from a snapshot, the pages join into the list the default pages join into: every workspace
/// once, in sidebar order, the same rows.
#[test]
fn pages_of_different_budgets_join_into_the_same_list() {
    let mux = session("page-bytes-join", 400, 1_000);
    for first in [json!({}), json!({"snapshot": true})] {
        let (writer, _) = captured_writer();
        let before = read(&mux, &writer, first.clone(), json!({}));
        let (writer, _) = captured_writer();
        let sized = read(&mux, &writer, first.clone(), json!({"page_bytes": 300_000}));
        // Budgets that change from page to page, as a phone's do with its link.
        let (writer, _) = captured_writer();
        let mut mixed = vec![run_on(&mux, &writer, {
            let mut request = json!({"cmd": "list-workspaces", "limit": 100_000});
            for (key, value) in first.as_object().unwrap() {
                request[key] = value.clone();
            }
            request
        })];
        let budgets = [150_000, 64 * 1024, 1_000_000, 1, 90_000];
        while let Some(next) =
            mixed.last().and_then(|page| page.get("next")).and_then(Value::as_u64)
        {
            let mut request = json!({"cmd": "list-workspaces", "limit": 100_000, "after": next,
                                     "page_bytes": budgets[mixed.len() % budgets.len()]});
            if let Some(snapshot) = mixed[0].get("snapshot") {
                request["snapshot"] = snapshot.clone();
            }
            mixed.push(run_on(&mux, &writer, request));
        }
        let joined = |pages: &[Value]| {
            pages.iter().flat_map(|page| rows(page).clone()).collect::<Vec<Value>>()
        };
        let expected = joined(&before);
        assert_eq!(expected.len(), 400, "{first}");
        assert!(before.len() > 6, "{first}: the default read took {} pages", before.len());
        assert!(sized.len() < before.len() / 2, "{first}: {} of {}", sized.len(), before.len());
        // The first page is the default one whatever the later pages ask.
        assert_eq!(ids(&sized[0]), ids(&before[0]), "{first}");
        assert!(row_bytes(&sized[0]) <= LIST_WORKSPACES_PAGE_BYTES);
        for page in &sized[1..] {
            assert!(row_bytes(page) <= 300_000, "{first}: {} bytes of rows", row_bytes(page));
        }
        assert_eq!(joined(&sized), expected, "{first}: one budget");
        assert_eq!(joined(&mixed), expected, "{first}: budgets that change");
        if first.get("snapshot").is_some() {
            // Each page of a snapshot names it and its revision, whatever its size.
            for pages in [&sized, &mixed] {
                for page in pages {
                    assert_eq!(page["snapshot"], pages[0]["snapshot"]);
                    assert!(page["snapshot"].is_string());
                    assert_eq!(page["page_tree_revision"], pages[0]["page_tree_revision"]);
                }
            }
        }
    }
    mux.shutdown();
}

/// `page_bytes` sizes pages only: without `limit` the reply is the whole tree as before, and a
/// null one is no budget.
#[test]
fn page_bytes_without_limit_changes_nothing() {
    let mux = session("page-bytes-no-limit", 6, 10);
    let whole = run(&mux, json!({"cmd": "list-workspaces"}));
    let sized = run(&mux, json!({"cmd": "list-workspaces", "page_bytes": 300_000}));
    assert_eq!(sized.to_string(), whole.to_string());
    assert!(sized.get("next").is_none() && sized.get("total").is_none(), "{sized}");
    let page = run(&mux, json!({"cmd": "list-workspaces", "limit": 2}));
    let null = run(&mux, json!({"cmd": "list-workspaces", "limit": 2, "page_bytes": null}));
    assert_eq!(null.to_string(), page.to_string());
    mux.shutdown();
}
