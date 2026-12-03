use super::*;
use crate::hub::session_pages::{session_list_reply, sort_session_summaries};
use serde_json::json;

fn ids(reply: &Value) -> Vec<&str> {
    reply["sessions"].as_array().unwrap().iter().map(|r| r["sessionId"].as_str().unwrap()).collect()
}

/// Ten thousand chats, newest first: one titled "needle" near the oldest, two archived.
fn many() -> Vec<Value> {
    let mut rows: Vec<Value> = (0..10_000u64)
        .map(|n| {
            json!({"sessionId": format!("c{n:05}"), "updatedAt": 20_000 - n, "status": "idle",
                   "harness": "claude", "cwd": format!("/Users/me/src/app{}", n % 7),
                   "title": format!("Chat number {n}"), "lastPrompt": "fix the build"})
        })
        .collect();
    rows[9_990]["title"] = json!("Find the Needle in the list");
    rows[3]["tags"] = json!({"archived": "1700000000000"});
    rows[9_995]["tags"] = json!({"archived": "1700000000000", "pin": "1"});
    sort_session_summaries(&mut rows);
    rows
}

/// CHATS-SEARCH: a search with no match is answered at once, empty and with no cursor, not by
/// paging through every chat (the phone filtered only the rows it held, so "No Results" waited for
/// all 10,000 of them); a match far down the list is on the first page.
#[test]
fn a_search_reads_every_chat_in_one_round_trip() {
    let rows = many();
    let none = session_list_reply(rows.clone(), &json!({"query": "zebra", "limit": 100})).unwrap();
    assert!(ids(&none).is_empty(), "{none}");
    assert!(none["nextCursor"].is_null(), "a search with no match has more pages: {none}");

    let found = session_list_reply(rows.clone(), &json!({"query": "NEEDLE list", "limit": 100}));
    assert_eq!(ids(&found.unwrap()), ["c09990"]);

    // The words match in any field: the folder, the harness, the last prompt.
    let folder = session_list_reply(rows.clone(), &json!({"query": "app3", "limit": 2})).unwrap();
    assert_eq!(ids(&folder), ["c00003", "c00010"]);
    assert!(folder["nextCursor"].is_string(), "more matches past the first page");
    let words = json!({"query": "claude build number 42", "limit": 100});
    assert!(ids(&session_list_reply(rows.clone(), &words).unwrap()).contains(&"c00042"));
    // Every word must match; one word across two fields does not.
    let across = json!({"query": "buildchat", "limit": 100});
    assert!(ids(&session_list_reply(rows, &across).unwrap()).is_empty());
}

/// The archived scope narrows the list before the page is cut: Archived lists only the archived
/// chats, Chats every other one, and a search keeps its scope.
#[test]
fn the_archived_scope_filters_before_the_page() {
    let rows = many();
    let archived =
        session_list_reply(rows.clone(), &json!({"archived": true, "limit": 50})).unwrap();
    assert_eq!(ids(&archived), ["c00003", "c09995"]);
    assert!(archived["nextCursor"].is_null());
    let chats = session_list_reply(rows.clone(), &json!({"archived": false, "limit": 3})).unwrap();
    assert_eq!(ids(&chats), ["c00000", "c00001", "c00002"]);
    let found =
        session_list_reply(rows, &json!({"query": "number 3", "archived": true, "limit": 50}));
    assert_eq!(ids(&found.unwrap()), ["c00003"]);
}

/// A search pages like the list: the matches in the list's order, each once, with the cursor of
/// the rest, whatever the page size.
#[test]
fn a_search_pages_every_match_once() {
    let rows = many();
    let every: Vec<String> =
        ids(&session_list_reply(rows.clone(), &json!({"query": "app5"})).unwrap())
            .into_iter()
            .map(str::to_owned)
            .collect();
    // n % 7 == 5 for n below 10,000: 1,428 chats.
    assert_eq!(every.len(), 1_428);
    for limit in [1usize, 7, 500] {
        let (mut read, mut cursor) = (Vec::new(), Value::Null);
        loop {
            let params = json!({"query": "app5", "limit": limit, "cursor": cursor});
            let reply = session_list_reply(rows.clone(), &params).unwrap();
            assert!(ids(&reply).len() <= limit);
            read.extend(ids(&reply).into_iter().map(str::to_owned));
            cursor = reply["nextCursor"].clone();
            if cursor.is_null() {
                break;
            }
            // One match a page: twenty pages show the walk; the rest is the same.
            if limit == 1 && read.len() >= 20 {
                break;
            }
        }
        let expected = if limit == 1 { &every[..read.len()] } else { &every[..] };
        assert_eq!(read, expected, "limit {limit}");
    }
}

#[test]
fn a_search_is_read_as_asked() {
    assert_eq!(ListSearch::of(&json!({})).unwrap(), None);
    assert_eq!(ListSearch::of(&json!({"query": "  ", "archived": null})).unwrap(), None);
    assert!(ListSearch::of(&json!({"query": 3})).is_err());
    assert!(ListSearch::of(&json!({"archived": "yes"})).is_err());
    assert!(ListSearch::of(&json!({"query": "x".repeat(300)})).is_err());
    assert!(crate::hub::session_pages::refuse_watch_filters(&json!({"query": "a"})).is_err());
    assert!(crate::hub::session_pages::refuse_watch_filters(&json!({"archived": false})).is_err());
    assert!(crate::hub::session_pages::refuse_watch_filters(&json!({"query": ""})).is_ok());
}

/// A row's archive is read as this daemon reads its own chats' and the phone reads a row: an
/// expired tag, or one valued empty or `false`, is no archive.
#[test]
fn a_rows_archive_is_one_in_force() {
    let now = 1_000;
    let archived = |tags: Value| summary_archived(&json!({"tags": tags}), now);
    assert!(archived(json!({"archived": "1700000000000"})));
    assert!(archived(json!({"archived": {"value": "1"}})));
    assert!(archived(json!({"archived": {"value": "1", "expires_at": 2_000}})));
    assert!(!archived(json!({"archived": {"value": "1", "expires_at": 1_000}})));
    assert!(!archived(json!({"archived": ""})));
    assert!(!archived(json!({"archived": "false"})));
    assert!(!archived(json!({"archived": {"value": "false"}})));
    assert!(!archived(json!({"archived": null})));
    assert!(!archived(json!({})));
    assert!(summary_archived(&json!({"archived": true}), now));
}

/// Case folds as the palette's search folds it (Greek final sigma too); no archived scope finds
/// both scopes.
#[test]
fn a_search_folds_case() {
    let search = ListSearch::of(&json!({"query": "ΟΣ fix"})).unwrap().unwrap();
    assert!(search.admits(false, Some("ΠΟΣ"), Some("FIX it"), "/p", "claude"));
    assert!(search.admits(true, Some("πος"), Some("Fix"), "/p", "claude"));
    assert!(!search.admits(false, Some("ΠΟΣ"), Some("ship it"), "/p", "claude"));
}

/// Through the hub: this daemon's chats are searched from their metadata before the page is
/// picked (none built to be looked at), in a page by `limit` (the phone's read), in a whole read
/// (no `limit`), and with `fields: ["sessionId"]` (ids only, the Workspaces search's read).
#[tokio::test]
async fn the_hub_searches_its_own_chats_before_the_page() {
    use crate::hub::Hub;
    use crate::hub::list_guard::BuiltRow;
    let hub =
        Hub::new(crate::config::Config::default(), Box::new(crate::store::MemoryStore::default()));
    for n in 0..300u64 {
        let mut meta: crate::store::SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": format!("s{n:03}"), "name": format!("chat-{n}"),
            "harness": "codex", "cwd": "/Users/me/src/web", "status": "idle", "createdAt": 1,
            "updatedAt": 1_000 + n, "title": format!("Session {n}"), "lastPrompt": "ship it"
        }))
        .unwrap();
        if n == 7 {
            meta.title = Some("Refactor the ledger".into());
        }
        if n == 8 {
            meta.last_prompt = Some("why is the LEDGER slow".into());
            meta.tags.insert(
                ARCHIVED_TAG.into(),
                crate::store::Tag { value: "1".into(), expires_at: None },
            );
        }
        drop(hub.insert_test_session(meta));
    }
    hub.warm_list_order_for_test();
    let page = |params: Value| -> (Vec<String>, Option<Value>) {
        let (rows, next) = hub.session_page_rows(&params, false).unwrap();
        let ids = rows
            .iter()
            .map(|row| match row {
                BuiltRow::Tree(row) => row["sessionId"].as_str().unwrap().to_owned(),
                BuiltRow::Peer(_, row) => row.summary.session_id().unwrap().to_owned(),
            })
            .collect();
        (ids, next)
    };
    let (found, next) =
        page(json!({"query": "ledger", "limit": 100, "localOnly": true, "topLevelOnly": true}));
    assert_eq!(found, ["s008", "s007"]);
    assert_eq!(next, Some(Value::Null));
    let (chats, _) =
        page(json!({"query": "ledger", "archived": false, "limit": 100, "localOnly": true}));
    assert_eq!(chats, ["s007"]);
    let (archived, _) = page(json!({"archived": true, "limit": 100, "localOnly": true}));
    assert_eq!(archived, ["s008"]);
    let (none, next) = page(json!({"query": "zebra", "limit": 100, "localOnly": true}));
    assert!(none.is_empty());
    assert_eq!(next, Some(Value::Null));

    let whole =
        hub.session_list_text(&json!({"query": "ledger"}), false, true, usize::MAX).unwrap();
    assert_eq!(ids(&serde_json::from_str(&whole).unwrap()), ["s008", "s007"]);
    let (ids_only, _) = hub
        .session_page_rows(
            &json!({"query": "ledger", "limit": 256, "fields": ["sessionId"]}),
            false,
        )
        .unwrap();
    let ids_only: Vec<String> = ids_only
        .into_iter()
        .map(|row| {
            let BuiltRow::Tree(row) = row else { panic!("own row") };
            assert!(row.get("title").is_none() && row.get("lastPrompt").is_none(), "{row}");
            row["sessionId"].as_str().expect("an id-only row names its chat").to_owned()
        })
        .collect();
    assert_eq!(ids_only, ["s008", "s007"]);
    hub.shutdown_all().await;
}
