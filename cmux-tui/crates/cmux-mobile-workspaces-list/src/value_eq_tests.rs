use super::*;
use crate::doc_follow::{DocFollow, Step};
use crate::json_scan::{extract_document_slice, u64_eq_str};
use cmux_layout_reducer::sidebar_doc::{Body, Doc, Item, Section, SectionKind, WorkspaceRef};
use cmux_layout_reducer::sidebar_layout::Region;
use serde_json::json;

fn sample_doc(n_items: usize) -> Doc {
    let mut sections = vec![
        Section::pinned(),
        Section::new(
            "sec_m_mac1",
            SectionKind::Machine { session_id: "mac1".into() },
            Region::Middle,
        ),
    ];
    if let Some(s) = sections.get_mut(1) {
        s.order = "a0".into();
    }
    let mut items = Vec::with_capacity(n_items);
    for i in 0..n_items {
        let mut item = Item::workspace(WorkspaceRef::new("mac1", &format!("ws_{i}")), "sec_m_mac1");
        item.order = format!("k{i:04}");
        items.push(item);
    }
    Doc::from_parts(42, sections, items)
}

#[test]
fn extract_document_slice_matches_serde_json_value() {
    let doc = sample_doc(8);
    let wrapped = serde_json::to_vec(&json!({"ok": true, "result": doc})).unwrap();
    let bare = serde_json::to_vec(&doc).unwrap();
    let no_rev = serde_json::to_vec(&json!({"ok": true, "result": {"foo": 1}})).unwrap();
    let escaped_key = br#"{"res\u0075lt":{"revision":"1","sections":[],"items":[]}}"#.to_vec();
    let invalid = b"{not valid json".to_vec();
    let dup_result = serde_json::to_vec(&json!({"result": {"revision": "1"}, "ok": true})).unwrap();

    let sl_wrapped = extract_document_slice(&wrapped).unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(sl_wrapped).unwrap(),
        serde_json::to_value(&doc).unwrap()
    );
    let sl_bare = extract_document_slice(&bare).unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(sl_bare).unwrap(),
        serde_json::to_value(&doc).unwrap()
    );
    let sl_no_rev = extract_document_slice(&no_rev).unwrap();
    assert_eq!(sl_no_rev, no_rev.as_slice());
    assert!(extract_document_slice(&escaped_key).is_none());
    assert!(extract_document_slice(&invalid).is_none());
    assert!(extract_document_slice(&dup_result).is_some());
}

#[test]
fn value_eq_matches_to_value_on_sections_and_items() {
    let doc = sample_doc(4);
    for sec in doc.sections() {
        let v = serde_json::to_value(sec).unwrap();
        assert!(value_eq(sec, &v));
        let mut mutated = v.clone();
        if let Some(m) = mutated.as_object_mut() {
            m.insert("unknown_future_field".into(), json!(true));
        }
        assert!(!value_eq(sec, &mutated));
    }
    for item in doc.items_in_order() {
        let v = serde_json::to_value(item).unwrap();
        assert!(value_eq(item, &v));
        let mut mutated = v.clone();
        if let Some(m) = mutated.as_object_mut() {
            m.insert("order".into(), json!("different"));
        }
        assert!(!value_eq(item, &mutated));
    }
    let mut group = Item::new(
        "itm_g_1",
        "sec_m_mac1",
        Body::Group {
            name: "Work".into(),
            color: Some("#ff0000".into()),
            icon: None,
            collapsed: true,
            profile: None,
        },
    );
    group.extra.insert("sort".into(), json!("name"));
    let gv = serde_json::to_value(&group).unwrap();
    assert!(value_eq(&group, &gv));
}

#[test]
fn doc_follow_load_document_and_apply_parity() {
    let doc = sample_doc(5);
    let reply = serde_json::to_vec(&json!({"ok": true, "result": doc})).unwrap();
    let mut follow = DocFollow::load(&reply).expect("valid doc loads");
    assert_eq!(follow.revision(), 42);
    let expected_bytes = serde_json::to_vec(&json!({"ok": true, "result": doc})).unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&follow.document()).unwrap(),
        serde_json::from_slice::<Value>(&expected_bytes).unwrap()
    );

    let mut future_reply: Value = serde_json::from_slice(&reply).unwrap();
    future_reply["result"]["sections"][0]["future_flag"] = json!(1);
    assert!(DocFollow::load(&serde_json::to_vec(&future_reply).unwrap()).is_none());

    let mut new_item = Item::workspace(WorkspaceRef::new("mac1", "ws_99"), "sec_m_mac1");
    new_item.order = "z9".into();
    let upsert = serde_json::to_vec(&json!({
        "revision": "43",
        "previous_revision": "42",
        "changes": [{
            "kind": "state_upsert",
            "resource": "sidebar_item",
            "id": new_item.id,
            "value": new_item,
        }]
    }))
    .unwrap();
    match follow.apply(&upsert) {
        Step::Applied(bytes) => {
            let parsed: Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(parsed["ok"], json!(true));
            assert_eq!(parsed["result"]["revision"], json!("43"));
        }
        other => panic!("expected Applied, got {other:?}"),
    }

    assert_eq!(follow.apply(&upsert), Step::Held);

    let unknown = serde_json::to_vec(&json!({
        "revision": "44",
        "previous_revision": "43",
        "changes": [{"kind": "state_upsert", "resource": "future_row", "id": "x", "value": {}}]
    }))
    .unwrap();
    assert_eq!(follow.apply(&unknown), Step::Reread);
}

#[test]
fn u64_eq_str_boundaries() {
    for n in [0u64, 1, 9, 10, 42, 999_999, u64::MAX] {
        let s = n.to_string();
        assert!(u64_eq_str(n, &s));
        assert!(!u64_eq_str(n, &format!("0{s}")));
        assert!(!u64_eq_str(n, ""));
    }
}
