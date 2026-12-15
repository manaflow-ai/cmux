use super::*;
use crate::rpc::method;
use serde_json::json;

fn page(created: u64, last: u64, first: u64, count: u64) -> Value {
    sized_page(created, last, first, count, 1)
}

/// A page whose records each hold `text` bytes of text.
fn sized_page(created: u64, last: u64, first: u64, count: u64, text: usize) -> Value {
    let text = "x".repeat(text);
    let events: Vec<Value> =
        (first..first + count).map(|seq| json!({"seq": seq, "text": text})).collect();
    json!({
        "events": events,
        "hasMore": first > 1,
        "lastSeq": last,
        "pageThrough": first + count - 1,
        "createdAt": created,
        "peer": "far",
        "via": "hub",
    })
}

fn older(before: u64) -> (Key, Value) {
    let params = json!({"beforeSeq": before, "limit": 10, "maxBytes": 40960});
    (Key::of("far", "chat", method::MUX_EVENTS, &params).unwrap(), params)
}

fn tail() -> (Key, Value) {
    let params = json!({"limit": 10, "maxBytes": 40960});
    (Key::of("far", "chat", method::MUX_EVENTS, &params).unwrap(), params)
}

/// An older page read once answers the same ask again, with the newest `lastSeq` read since.
#[test]
fn an_older_page_is_read_once() {
    let mirror = Mirror::default();
    let (key, params) = older(50);
    assert!(mirror.get(&key).is_none());
    mirror.keep(&params, &key, &page(7, 100, 40, 10));
    let again = mirror.get(&key).expect("kept");
    assert_eq!(again["events"].as_array().unwrap().len(), 10);
    assert_eq!(again["pageThrough"], 49);
    assert_eq!(again["peer"], "far");
    assert_eq!(again["mirror"], true);
    // The chat grew: the page is the same, its `lastSeq` the newest read.
    let (tail_key, tail_params) = tail();
    mirror.keep(&tail_params, &tail_key, &page(7, 120, 111, 10));
    assert_eq!(mirror.get(&key).unwrap()["lastSeq"], 120);
    assert_eq!(mirror.len(), 1, "the tail page is never kept");
}

/// A page that reads to the log's end changes as the log grows: never kept.
#[test]
fn a_page_to_the_end_is_not_kept() {
    let mirror = Mirror::default();
    let (key, params) = older(101);
    mirror.keep(&params, &key, &page(7, 100, 91, 10));
    assert!(mirror.get(&key).is_none());
    let (key, params) = tail();
    mirror.keep(&params, &key, &page(7, 100, 91, 10));
    assert!(mirror.get(&key).is_none());
    assert_eq!(mirror.len(), 0);
}

/// Another journal of the same id, or a log cut back, drops every copy of the chat.
#[test]
fn a_new_journal_or_a_cut_drops_the_chat() {
    let mirror = Mirror::default();
    let (key, params) = older(50);
    let (tail_key, tail_params) = tail();
    mirror.keep(&params, &key, &page(7, 100, 40, 10));
    mirror.keep(&tail_params, &tail_key, &page(8, 100, 91, 10));
    assert!(mirror.get(&key).is_none(), "another createdAt");

    mirror.keep(&params, &key, &page(8, 100, 40, 10));
    assert!(mirror.get(&key).is_some());
    mirror.keep(&tail_params, &tail_key, &page(8, 60, 51, 10));
    assert!(mirror.get(&key).is_none(), "lastSeq went back");
}

/// Only `_acpmux/events` pages are kept, and each is its own ask: another budget or kinds is
/// another key.
#[test]
fn only_events_pages_have_a_key() {
    let params = json!({"beforeSeq": 50});
    assert!(Key::of("far", "chat", method::MUX_ATTACH, &params).is_none());
    assert!(Key::of("far", "chat", method::MUX_INFO, &params).is_none());
    let mirror = Mirror::default();
    let (key, params) = older(50);
    mirror.keep(&params, &key, &page(7, 100, 40, 10));
    let other = json!({"beforeSeq": 50, "limit": 10, "maxBytes": 20480});
    assert!(mirror.get(&Key::of("far", "chat", method::MUX_EVENTS, &other).unwrap()).is_none());
}

/// The copies stay within `MIRROR_BYTES`: the least recently used page goes first.
#[test]
fn the_least_recently_used_page_goes_first() {
    let mirror = Mirror::default();
    let mut keys = Vec::new();
    for before in (100..10_000).step_by(100) {
        let (key, params) = older(before);
        // About 5 KiB a page: under `PAGE_BYTES`, and 99 of them well past `MIRROR_BYTES`.
        mirror.keep(&params, &key, &sized_page(7, 20_000, before - 10, 10, 500));
        // The first page is read again each time, so it stays.
        if let Some((first, _)) = keys.first() {
            assert!(mirror.get(first).is_some(), "the page in use stays");
        }
        keys.push((key, before));
    }
    let inner = mirror.inner.lock().unwrap();
    assert!(keys.len() * 5000 > MIRROR_BYTES, "the pages do not fill the mirror");
    assert!(inner.bytes <= MIRROR_BYTES);
    assert!(inner.pages.len() < keys.len(), "some pages went");
    assert!(inner.pages.contains_key(&keys[0].0));
    assert!(!inner.pages.contains_key(&keys[1].0), "the least recently used went");
}
