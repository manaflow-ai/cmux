//! `list-workspaces-digest-v1`: a connection that declared it gets a digest beside each row, a
//! cursor the daemon cannot answer is told which workspaces there are and each row's digest, and
//! `rows` reads the rows that differ. A connection that did not declare it reads as before.

use super::super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::server::{Command, handle_command};

fn run_on(mux: &Arc<Mux>, writer: &MessageWriter, request: Value) -> Value {
    let command: Command = serde_json::from_value(request).unwrap();
    handle_command(mux, mux.local_test_client(0), command, writer).unwrap()
}

fn session(name: &str, count: usize) -> (Arc<Mux>, Vec<u64>) {
    let mux = Mux::new_for_test(name, SurfaceOptions::default());
    let mut ids = Vec::new();
    for index in 0..count {
        let created = mux.create_empty_workspace(Some(format!("w{index}")), None, None).unwrap();
        ids.push(created.workspace);
    }
    (mux, ids)
}

fn digests_of(reply: &Value) -> Vec<Vec<u8>> {
    let bytes = base64::engine::general_purpose::STANDARD_NO_PAD
        .decode(reply["digests"].as_str().unwrap_or_default())
        .unwrap();
    bytes.chunks(DIGEST_BYTES).map(<[u8]>::to_vec).collect()
}

fn digesting() -> MessageWriter {
    let (writer, _) = captured_writer();
    writer.set_list_digests(true);
    writer
}

#[test]
fn a_digest_does_not_depend_on_key_order_and_moves_with_any_value() {
    let row = json!({"id": 7, "name": "a", "screens": [{"id": 1, "panes": []}], "pinned": false});
    let same = json!({"pinned": false, "screens": [{"panes": [], "id": 1}], "name": "a", "id": 7});
    assert_eq!(row_digest(&row), row_digest(&same));
    for other in [
        json!({"id": 7, "name": "b", "screens": [{"id": 1, "panes": []}], "pinned": false}),
        json!({"id": 7, "name": "a", "screens": [{"id": 2, "panes": []}], "pinned": false}),
        json!({"id": 7, "name": "a", "screens": [{"id": 1, "panes": []}], "pinned": true}),
        json!({"id": 7, "name": "a", "screens": [{"id": 1, "panes": []}]}),
        json!({"id": 7, "name": "a", "screens": [{"id": 1}, {"panes": []}], "pinned": false}),
        json!({"id": 7, "name": "", "screens": [{"id": 1, "panes": []}], "pinned": false, "a": ""}),
    ] {
        assert_ne!(row_digest(&row), row_digest(&other), "{other}");
    }
}

#[test]
fn pages_and_deltas_carry_a_digest_for_each_row_only_when_declared() {
    let (mux, ids) = session("digest-pages", 9);
    let (plain, _) = captured_writer();
    let page = run_on(&mux, &plain, json!({"cmd": "list-workspaces", "limit": 4}));
    assert!(page.get("digests").is_none(), "not declared: {page}");
    let stale = run_on(
        &mux,
        &plain,
        json!({"cmd": "list-workspaces", "limit": 4, "since": {"epoch": "", "seq": 0}}),
    );
    assert_eq!(
        stale.as_object().unwrap().keys().filter(|key| *key != "lines_written_before_read").count(),
        4,
        "since_stale as before: {stale}"
    );
    let refused = serde_json::from_value::<Command>(
        json!({"cmd": "list-workspaces", "limit": 4, "rows": [1]}),
    )
    .map(|command| handle_command(&mux, mux.local_test_client(0), command, &plain));
    assert!(refused.unwrap().is_err(), "rows needs the capability");

    let writer = digesting();
    let page = run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 4}));
    let rows = page["workspaces"].as_array().unwrap();
    let digests = digests_of(&page);
    assert_eq!(digests.len(), rows.len());
    for (row, digest) in rows.iter().zip(&digests) {
        assert_eq!(digest.as_slice(), row_digest(row).as_slice());
    }
    // A whole tree (no `limit`) carries none.
    let whole = run_on(&mux, &writer, json!({"cmd": "list-workspaces"}));
    assert!(whole.get("digests").is_none());

    // A delta's digests are of its `changed` rows.
    let told = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 4, "since": {"epoch": "", "seq": 0}}),
    );
    assert!(mux.rename_workspace(ids[5], "renamed".into()));
    let delta = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 4,
               "since": {"epoch": told["epoch"], "seq": told["seq"]}}),
    );
    assert_eq!(delta["delta"], json!(true), "{delta}");
    let changed = delta["changed"].as_array().unwrap();
    assert_eq!(changed.len(), 1);
    assert_eq!(digests_of(&delta), vec![row_digest(&changed[0]).to_vec()]);
    mux.shutdown();
}

#[test]
fn a_cursor_the_daemon_cannot_answer_is_told_the_rows_there_are_and_rows_reads_the_ones_that_differ()
 {
    let (mux, ids) = session("digest-stale", 12);
    let writer = digesting();
    let list = |writer: &MessageWriter| {
        let page = run_on(&mux, writer, json!({"cmd": "list-workspaces", "limit": 100_000}));
        page["workspaces"].as_array().unwrap().clone()
    };
    // What the phone kept: the rows and their digests.
    let kept = list(&writer);
    let kept_digests = kept
        .iter()
        .map(|row| (row["id"].as_u64().unwrap(), row_digest(row)))
        .collect::<HashMap<_, _>>();

    assert!(mux.rename_workspace(ids[2], "two".into()));
    assert!(mux.close_workspace(ids[4]));
    assert!(mux.move_workspace(ids[11], 0));
    mux.create_empty_workspace(Some("new".into()), None, None).unwrap();

    // A cursor of another daemon run.
    let stale = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 100_000,
               "since": {"epoch": "0000000000000000", "seq": 3}}),
    );
    assert_eq!(stale["since_stale"], json!(true), "{stale}");
    let now = list(&writer);
    let order =
        stale["order"].as_array().unwrap().iter().filter_map(Value::as_u64).collect::<Vec<_>>();
    assert_eq!(order, now.iter().map(|row| row["id"].as_u64().unwrap()).collect::<Vec<_>>());
    assert_eq!(stale["total"], json!(now.len()));
    let digests = digests_of(&stale);
    assert_eq!(digests.len(), order.len());
    let differ = order
        .iter()
        .zip(&digests)
        .filter(|(id, digest)| {
            kept_digests.get(id).map(|kept| kept.as_slice()) != Some(digest.as_slice())
        })
        .map(|(id, _)| *id)
        .collect::<Vec<_>>();
    // The list is newest first: the new row is the highest id.
    let new = now.iter().map(|row| row["id"].as_u64().unwrap()).max().unwrap();
    assert!(
        differ.contains(&ids[2]) && differ.contains(&new),
        "the renamed row and the new one: {differ:?}"
    );
    // The row that was the selected one may differ too (the new one is selected now); no other does.
    assert!(differ.iter().all(|id| [ids[2], ids[11], new].contains(id)), "{differ:?}");

    // The rows that differ, in the order asked; an id that names nothing is left out.
    let mut asked = differ.clone();
    asked.push(ids[4]);
    let page =
        run_on(&mux, &writer, json!({"cmd": "list-workspaces", "limit": 100_000, "rows": asked}));
    assert!(page.get("next").is_none(), "{page}");
    let read = page["workspaces"].as_array().unwrap();
    assert_eq!(read.iter().map(|row| row["id"].as_u64().unwrap()).collect::<Vec<_>>(), differ);
    assert_eq!(digests_of(&page).len(), read.len());

    // Kept rows whose digest matched, the rows read, in the order told: the Mac's list.
    let by_id = kept
        .iter()
        .chain(read.iter())
        .map(|row| (row["id"].as_u64().unwrap(), row.clone()))
        .collect::<HashMap<_, _>>();
    let rebuilt = order.iter().map(|id| by_id[id].clone()).collect::<Vec<_>>();
    assert_eq!(rebuilt, now);

    // The cursor it gave answers from there: nothing changed since.
    let after = run_on(
        &mux,
        &writer,
        json!({"cmd": "list-workspaces", "limit": 100_000,
               "since": {"epoch": stale["epoch"], "seq": stale["seq"]}}),
    );
    assert_eq!(after["delta"], json!(true), "{after}");
    assert_eq!(after["changed"], json!([]));
    assert!(after.get("order").is_none(), "{after}");
    mux.shutdown();
}

#[test]
fn rows_come_in_pages_of_the_list_page_budget() {
    let (mux, ids) = session("digest-rows-pages", 200);
    for id in &ids {
        assert!(mux.rename_workspace(*id, "a long workspace name ".repeat(45)));
    }
    let writer = digesting();
    let mut read = Vec::new();
    let mut from = 0;
    let mut pages = 0;
    loop {
        let page = run_on(
            &mux,
            &writer,
            json!({"cmd": "list-workspaces", "limit": 100_000, "rows": ids[from..]}),
        );
        let rows = page["workspaces"].as_array().unwrap();
        let bytes: usize = rows.iter().map(|row| row.to_string().len() + 1).sum();
        assert!(rows.len() == 1 || bytes <= LIST_WORKSPACES_PAGE_BYTES, "{bytes} bytes of rows");
        read.extend(rows.iter().map(|row| row["id"].as_u64().unwrap()));
        pages += 1;
        match page.get("next").and_then(Value::as_u64) {
            Some(next) => from += next as usize,
            None => break,
        }
    }
    assert!(pages > 1, "200 rows of 1 KB are more than one page");
    assert_eq!(read, ids);
    mux.shutdown();
}
