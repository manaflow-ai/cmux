//! Independent assertions over the public layout-export JSON, not the raw
//! daemon tree. Keep these helpers together so tests for exported layout
//! changes can inspect the oracle without reading the CLI process harness.

pub(super) fn layout_leaf_count(node: &serde_json::Value) -> usize {
    match node["kind"].as_str() {
        Some("leaf") => 1,
        Some("split") => layout_leaf_count(&node["first"]) + layout_leaf_count(&node["second"]),
        Some("viewport") => node["columns"]
            .as_array()
            .unwrap()
            .iter()
            .map(|column| layout_leaf_count(&column["root"]))
            .sum(),
        Some("stack") => node["pane_ids"].as_array().unwrap().len(),
        other => panic!("unexpected public layout node {other:?}: {node}"),
    }
}

pub(super) fn first_layout_split_id(node: &serde_json::Value) -> Option<&str> {
    match node["kind"].as_str() {
        Some("split") => node["split_id"]
            .as_str()
            .or_else(|| first_layout_split_id(&node["first"]))
            .or_else(|| first_layout_split_id(&node["second"])),
        Some("viewport") => node["columns"]
            .as_array()
            .into_iter()
            .flatten()
            .find_map(|column| first_layout_split_id(&column["root"])),
        _ => None,
    }
}

pub(super) fn layout_split_ratio(node: &serde_json::Value, split_id: &str) -> Option<f64> {
    match node["kind"].as_str() {
        Some("split") if node["split_id"].as_str() == Some(split_id) => node["ratio"].as_f64(),
        Some("split") => layout_split_ratio(&node["first"], split_id)
            .or_else(|| layout_split_ratio(&node["second"], split_id)),
        Some("viewport") => node["columns"]
            .as_array()
            .into_iter()
            .flatten()
            .find_map(|column| layout_split_ratio(&column["root"], split_id)),
        _ => None,
    }
}

#[test]
fn exported_viewport_counts_panes_and_finds_split_ratios() {
    let layout = serde_json::json!({
        "kind": "viewport",
        "columns": [
            {"root": {"kind": "leaf"}},
            {"root": {
                "kind": "split", "split_id": "outer", "ratio": 0.5,
                "first": {"kind": "stack", "pane_ids": ["a", "b"]},
                "second": {
                    "kind": "split", "split_id": "inner", "ratio": 0.75,
                    "first": {"kind": "leaf"},
                    "second": {"kind": "leaf"}
                }
            }}
        ]
    });

    assert_eq!(layout_leaf_count(&layout), 5);
    assert_eq!(first_layout_split_id(&layout), Some("outer"));
    assert_eq!(layout_split_ratio(&layout, "outer"), Some(0.5));
    assert_eq!(layout_split_ratio(&layout, "inner"), Some(0.75));
    assert_eq!(layout_split_ratio(&layout, "absent"), None);
}

#[test]
fn split_search_descends_when_parent_has_no_id() {
    let layout = serde_json::json!({
        "kind": "split",
        "first": {"kind": "leaf"},
        "second": {
            "kind": "split", "split_id": "child", "ratio": 0.25,
            "first": {"kind": "leaf"},
            "second": {"kind": "leaf"}
        }
    });

    assert_eq!(layout_leaf_count(&layout), 3);
    assert_eq!(first_layout_split_id(&layout), Some("child"));
    assert_eq!(layout_split_ratio(&layout, "child"), Some(0.25));
    assert_eq!(first_layout_split_id(&serde_json::json!({"kind": "leaf"})), None);
}
