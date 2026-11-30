//! The chrome.bookmarks bridge's rules (plans/cmux-next/bookmarks.md section
//! 4; app FFI op `bookmarks_chromium`): Chromium's bookmark models follow
//! cmux's trees. The app sends a profile's tree in listing order (pre-order)
//! and, when a Chromium store reported one, its event; this answers the
//! store's tree as Chromium takes it and the cmux ops the event asks for.
//! Ids: `bm_<32 hex>` in cmux is that UUID in Chromium; the roots are `bar`
//! and `other` on both sides. The app applies the ops through its ordinary
//! bookmark path (`bookmarks_apply` and the daemon); a refused one is undone
//! in Chromium by the sync that follows.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{Bookmark, is_root, validate_bookmark_id};

/// `{tree: [Bookmark], event?: <cmux_bookmarks_observe event>, now_ms}`.
#[derive(Debug, Clone, Deserialize)]
pub struct Request {
    #[serde(default)]
    pub tree: Vec<Bookmark>,
    #[serde(default)]
    pub event: Option<Value>,
    #[serde(default)]
    pub now_ms: u64,
}

/// `chromium_tree`: the `{"nodes": [...]}` text a store's sync sends (the
/// tree's pre-order). `ops`: what the event asks of cmux's tree, in order.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Response {
    pub chromium_tree: String,
    pub ops: Vec<Op>,
}

/// One cmux op. `create` carries the node in the listing shape (the app's
/// `BookmarkNode`); `update` the title and the URL as Chromium wrote it.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(tag = "op", rename_all = "lowercase")]
pub enum Op {
    Create {
        id: String,
        node: Node,
        index: Option<i64>,
    },
    Update {
        id: String,
        title: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        url: Option<String>,
    },
    Move {
        id: String,
        parent: String,
        index: i64,
    },
    Delete {
        id: String,
    },
}

/// A created node, in the listing's field names.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Node {
    pub id: String,
    pub parent: String,
    pub kind: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    pub created_ms: u64,
}

#[derive(Serialize)]
struct ChromiumNode<'a> {
    id: String,
    parent: String,
    kind: &'a str,
    title: &'a str,
    added_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    url: Option<&'a str>,
}

pub fn respond(request: Request) -> Response {
    let ops = request
        .event
        .as_ref()
        .map(|event| event_ops(event, &request.tree, request.now_ms))
        .unwrap_or_default();
    Response { chromium_tree: chromium_tree(&request.tree), ops }
}

/// `{"nodes": [...]}` in the tree's order.
pub fn chromium_tree(tree: &[Bookmark]) -> String {
    let nodes: Vec<ChromiumNode<'_>> = tree
        .iter()
        .map(|node| ChromiumNode {
            id: chromium_id(&node.id),
            parent: chromium_id(&node.parent),
            kind: if node.kind == "folder" { "folder" } else { "url" },
            title: &node.title,
            added_ms: node.created_ms,
            url: node.url.as_deref(),
        })
        .collect();
    serde_json::to_string(&serde_json::json!({ "nodes": nodes }))
        .unwrap_or_else(|_| "{\"nodes\":[]}".to_string())
}

/// The cmux ops of one Chromium event. An `added` node cmux already has and
/// a `removed` one it does not are no ops (cmux's own sync echoing back).
/// A malformed event asks for nothing.
pub fn event_ops(event: &Value, tree: &[Bookmark], now_ms: u64) -> Vec<Op> {
    let has = |id: &str| tree.iter().any(|node| node.id == id);
    let text = |key: &str| event.get(key).and_then(Value::as_str);
    let id = text("id").map(cmux_id);
    match text("op").unwrap_or_default() {
        "added" => {
            let mut seen = HashSet::new();
            event
                .get("nodes")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or_default()
                .iter()
                .filter_map(|node| added(node, now_ms))
                .filter(|op| match op {
                    Op::Create { id, .. } => !has(id) && seen.insert(id.clone()),
                    _ => false,
                })
                .collect()
        }
        "changed" => id
            .map(|id| Op::Update {
                id,
                title: text("title").unwrap_or_default().to_string(),
                url: text("url").map(str::to_string),
            })
            .into_iter()
            .collect(),
        "moved" => match (id, text("parent"), event.get("index").and_then(int)) {
            (Some(id), Some(parent), Some(index)) => {
                vec![Op::Move { id, parent: cmux_id(parent), index }]
            }
            _ => Vec::new(),
        },
        "removed" => id.filter(|id| has(id)).map(|id| Op::Delete { id }).into_iter().collect(),
        "reordered" => match (text("parent"), event.get("children").and_then(Value::as_array)) {
            (Some(parent), Some(children)) => {
                let parent = cmux_id(parent);
                children
                    .iter()
                    .filter_map(Value::as_str)
                    .zip(0..)
                    .map(|(child, index)| Op::Move {
                        id: cmux_id(child),
                        parent: parent.clone(),
                        index,
                    })
                    .collect()
            }
            _ => Vec::new(),
        },
        _ => Vec::new(),
    }
}

/// An integer, also as the app's JSON may write it (`2.0`).
fn int(value: &Value) -> Option<i64> {
    value.as_i64().or_else(|| value.as_f64().filter(|f| f.fract() == 0.0).map(|f| f as i64))
}

fn added(node: &Value, now_ms: u64) -> Option<Op> {
    let text = |key: &str| node.get(key).and_then(Value::as_str);
    let (id, parent, kind) = (cmux_id(text("id")?), cmux_id(text("parent")?), text("kind")?);
    let index = node.get("index").and_then(int)?;
    let folder = kind == "folder";
    let created_ms =
        node.get("added_ms").and_then(Value::as_f64).map_or(now_ms, |ms| ms.max(0.0) as u64);
    let node = Node {
        id: id.clone(),
        parent,
        kind: if folder { "folder" } else { "url" }.to_string(),
        title: text("title").unwrap_or_default().to_string(),
        url: if folder { None } else { text("url").map(str::to_string) },
        created_ms,
    };
    Some(Op::Create { id, node, index: Some(index) })
}

/// `bm_<32 hex>` as a lowercase UUID; roots and other ids unchanged.
pub fn chromium_id(id: &str) -> String {
    let Some(hex) = id.strip_prefix("bm_").filter(|_| validate_bookmark_id(id).is_ok()) else {
        return id.to_string();
    };
    let part = |range: std::ops::Range<usize>| hex.get(range).unwrap_or_default();
    [part(0..8), part(8..12), part(12..16), part(16..20), part(20..32)].join("-")
}

/// A Chromium UUID as `bm_<32 hex>`; roots unchanged.
pub fn cmux_id(id: &str) -> String {
    if is_root(id) {
        return id.to_string();
    }
    format!("bm_{}", id.replace('-', "").to_lowercase())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    const UUID: &str = "0123abcd-4567-89ef-0123-456789abcdef";
    const ID: &str = "bm_0123abcd456789ef0123456789abcdef";

    fn node(id: &str, parent: &str, kind: &str) -> Bookmark {
        serde_json::from_value(
            json!({"id": id, "parent": parent, "kind": kind, "title": "T", "created_ms": 5,
                                      "url": (kind == "url").then_some("https://a.example/")}),
        )
        .unwrap()
    }

    #[test]
    fn ids_round_trip_and_roots_stay() {
        assert_eq!(chromium_id(ID), UUID);
        assert_eq!(cmux_id(UUID), ID);
        assert_eq!(cmux_id(&UUID.to_uppercase()), ID);
        assert_eq!(chromium_id("bar"), "bar");
        assert_eq!(cmux_id("other"), "other");
        assert_eq!(chromium_id("bm_short"), "bm_short");
    }

    #[test]
    fn tree_is_chromium_nodes_in_order() {
        let tree = vec![
            node(ID, "bar", "url"),
            node("bm_ffffffffffffffffffffffffffffffff", "other", "folder"),
        ];
        let nodes: Value = serde_json::from_str(&chromium_tree(&tree)).unwrap();
        assert_eq!(
            nodes,
            json!({"nodes": [
                {"id": UUID, "parent": "bar", "kind": "url", "title": "T", "added_ms": 5, "url": "https://a.example/"},
                {"id": "ffffffff-ffff-ffff-ffff-ffffffffffff", "parent": "other", "kind": "folder", "title": "T", "added_ms": 5},
            ]})
        );
    }

    #[test]
    fn added_skips_known_nodes_and_defaults_time() {
        let tree = vec![node(ID, "bar", "url")];
        let event = json!({"op": "added", "nodes": [
            {"id": UUID, "parent": "bar", "index": 0, "kind": "url", "title": "A", "url": "https://a/"},
            {"id": "ffffffff-ffff-ffff-ffff-ffffffffffff", "parent": "bar", "index": 1, "kind": "folder", "title": "F", "added_ms": 7.9},
            {"id": "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee", "parent": "bar", "index": 2, "kind": "url", "title": "U", "url": "https://u/"},
        ]});
        let ops = event_ops(&event, &tree, 99);
        assert_eq!(
            serde_json::to_value(&ops).unwrap(),
            json!([
                {"op": "create", "id": "bm_ffffffffffffffffffffffffffffffff", "index": 1, "node":
                    {"id": "bm_ffffffffffffffffffffffffffffffff", "parent": "bar", "kind": "folder", "title": "F", "created_ms": 7}},
                {"op": "create", "id": "bm_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "index": 2, "node":
                    {"id": "bm_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "parent": "bar", "kind": "url", "title": "U", "url": "https://u/", "created_ms": 99}},
            ])
        );
    }

    #[test]
    fn changed_moved_removed_reordered() {
        let tree = vec![node(ID, "bar", "url")];
        let ops = |event: Value| serde_json::to_value(event_ops(&event, &tree, 0)).unwrap();
        assert_eq!(
            ops(json!({"op": "changed", "id": UUID, "title": "N"})),
            json!([{"op": "update", "id": ID, "title": "N"}])
        );
        assert_eq!(
            ops(json!({"op": "changed", "id": UUID, "url": "x"})),
            json!([{"op": "update", "id": ID, "title": "", "url": "x"}])
        );
        assert_eq!(
            ops(json!({"op": "moved", "id": UUID, "parent": "other", "index": 2})),
            json!([{"op": "move", "id": ID, "parent": "other", "index": 2}])
        );
        assert_eq!(ops(json!({"op": "removed", "id": UUID})), json!([{"op": "delete", "id": ID}]));
        assert_eq!(
            ops(json!({"op": "removed", "id": "ffffffff-ffff-ffff-ffff-ffffffffffff"})),
            json!([])
        );
        assert_eq!(
            ops(
                json!({"op": "reordered", "parent": "bar", "children": [UUID, "ffffffff-ffff-ffff-ffff-ffffffffffff"]})
            ),
            json!([{"op": "move", "id": ID, "parent": "bar", "index": 0},
                          {"op": "move", "id": "bm_ffffffffffffffffffffffffffffffff", "parent": "bar", "index": 1}])
        );
        assert_eq!(ops(json!({"op": "loaded"})), json!([]));
        assert_eq!(ops(json!({"op": "moved", "id": UUID})), json!([]));
    }
}
