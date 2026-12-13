//! The layout handle (`cmux_sidebar_layout_*`) through its C functions: the
//! rows cross once, a change answers a delta in the handle's own bytes, and a
//! call that names other rows than the held ones is stale.

use cmux_layout_reducer::sidebar_layout_bytes::{Reader, put_layout};
use cmux_layout_reducer::sidebar_layout_engine::{Layout, Metrics, Options, Section, make};
use cmux_layout_reducer_ffi::sidebar_layout_handle::*;
use cmux_layout_reducer_ffi::{ERR_INVALID, ERR_NULL, OK};
use serde_json::{Value, json};

fn metrics() -> Value {
    json!({"topPadding": 8.0, "bottomPadding": 12.0, "sectionHeaderHeight": 28.0, "sectionSpacing": 12.0,
           "rowHeight": 28.0, "rowHeightWithSubtitle": 44.0, "rowSpacing": 2.0, "emptySectionHeight": 28.0})
}

fn workspace(id: &str) -> Value {
    json!({"id": id, "height": 28.0})
}

fn section(ids: &[&str]) -> Value {
    json!({"kind": {"machine": {"id": "local", "kind": "local"}},
           "nodes": ids.iter().map(|id| json!({"workspace": workspace(id)})).collect::<Vec<_>>()})
}

fn made(ids: &[&str]) -> Layout {
    let section: Section = serde_json::from_value(section(ids)).expect("section");
    let metrics: Metrics = serde_json::from_value(metrics()).expect("metrics");
    make(&[section], &metrics, &Options::default())
}

fn seed(layout: *mut Layout_, rows: &Layout) -> u64 {
    let mut bytes = Vec::new();
    put_layout(&mut bytes, rows);
    unsafe { cmux_sidebar_layout_seed(layout, bytes.as_ptr(), bytes.len()) }
}

type Layout_ = cmux_layout_reducer_ffi::sidebar_layout_handle::Layout;

/// One apply: the code, the delta (copied out) and the next token.
fn apply(layout: *mut Layout_, token: u64, request: &Value) -> (i32, Vec<u8>, u64) {
    let request = serde_json::to_vec(request).expect("request");
    let (mut reply, mut reply_len, mut next) = (std::ptr::null(), 0usize, 0u64);
    let code = unsafe {
        cmux_sidebar_layout_apply(
            layout,
            token,
            request.as_ptr(),
            request.len(),
            &mut reply,
            &mut reply_len,
            &mut next,
        )
    };
    let delta = if code == OK {
        unsafe { std::slice::from_raw_parts(reply, reply_len) }.to_vec()
    } else {
        Vec::new()
    };
    (code, delta, next)
}

fn insert(ids: &[&str], node: usize) -> Value {
    let neighbour = |index: usize| json!({"index": index, "node": {"workspace": {"id": ids[index], "height": 0}}});
    let mut nodes = Vec::new();
    if node > 0 {
        nodes.push(neighbour(node - 1));
    }
    if node + 1 < ids.len() {
        nodes.push(neighbour(node + 1));
    }
    json!({"op": "insert", "section": {"kind": {"machine": {"id": "local", "kind": "local"}}, "nodeCount": ids.len()},
           "node": node, "workspace": workspace(ids[node]), "nodes": nodes, "pending": [], "active": ids[node]})
}

#[test]
fn a_change_answers_a_delta_and_other_rows_are_stale() {
    let layout = cmux_sidebar_layout_new();
    let config = serde_json::to_vec(&json!({"metrics": metrics(), "options": {}})).expect("config");
    assert_eq!(unsafe { cmux_sidebar_layout_configure(layout, config.as_ptr(), config.len()) }, OK);
    assert_eq!(unsafe { cmux_sidebar_layout_configure(layout, b"[]".as_ptr(), 2) }, ERR_INVALID);
    // No config: stale, whatever the token.
    let before = made(&["a", "b", "c"]);
    let token = seed(layout, &before);
    assert_ne!(token, 0);
    assert_eq!(apply(layout, token, &insert(&["a", "n", "b", "c"], 1)).0, STALE);
    assert_eq!(unsafe { cmux_sidebar_layout_configure(layout, config.as_ptr(), config.len()) }, OK);

    let (code, delta, next) = apply(layout, token, &insert(&["a", "n", "b", "c"], 1));
    assert_eq!(code, OK);
    assert!(next != 0 && next != token);
    let after = made(&["a", "n", "b", "c"]);
    let mut r = Reader::new(&delta);
    assert_eq!((r.u32(), r.u32(), r.u32()), (Some(1), Some(0), Some(1)), "one row in at 1");
    assert_eq!(r.f64(), Some(30.0), "its height and the spacing");
    assert_eq!(r.f64(), Some(after.total_height));
    assert_eq!(r.u32(), Some(4), "rows after");
    assert_eq!(
        (r.i32(), r.u32(), r.u8()),
        (Some(-1), Some(0), Some(0)),
        "one computer draws no header"
    );
    assert_eq!(r.u32(), Some(2), "b and c count one more node before them");
    assert_eq!((r.u32(), r.i32(), r.u32(), r.i32()), (Some(2), Some(-1), Some(3), Some(-1)));
    assert_eq!(r.rows(1).as_deref(), after.rows.get(1..2));
    assert!(r.is_empty());

    // The old token names rows the handle no longer holds.
    assert_eq!(apply(layout, token, &insert(&["a", "n", "b", "c"], 1)).0, STALE);
    let mut resized = 0u64;
    assert_eq!(unsafe { cmux_sidebar_layout_resize(layout, token, 0, 44.0, &mut resized) }, STALE);
    // The same insert again is the rule's refusal: the row is drawn.
    assert_eq!(apply(layout, next, &insert(&["a", "n", "b", "c"], 1)).0, REFUSED);
    assert_eq!(unsafe { cmux_sidebar_layout_resize(layout, next, 0, 44.0, &mut resized) }, OK);
    assert!(resized != 0 && resized != next);
    assert_eq!(
        unsafe { cmux_sidebar_layout_resize(layout, resized, 99, 44.0, &mut resized) },
        REFUSED
    );
    assert_eq!(apply(layout, resized, &json!({"op": "paint"})).0, ERR_INVALID);

    // Bytes that are not rows: no token, and the handle holds nothing.
    assert_eq!(unsafe { cmux_sidebar_layout_seed(layout, b"rows".as_ptr(), 4) }, 0);
    assert_eq!(apply(layout, resized, &insert(&["a", "n", "b", "c"], 1)).0, STALE);
    assert_ne!(seed(layout, &after), 0);

    unsafe { cmux_sidebar_layout_free(layout) };
    unsafe { cmux_sidebar_layout_free(std::ptr::null_mut()) };
    assert_eq!(
        unsafe {
            cmux_sidebar_layout_configure(std::ptr::null_mut(), config.as_ptr(), config.len())
        },
        ERR_NULL
    );
    assert_eq!(
        unsafe { cmux_sidebar_layout_seed(std::ptr::null_mut(), config.as_ptr(), config.len()) },
        0
    );
}
