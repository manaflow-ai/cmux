//! Stateful access to `cmux_layout_reducer::layout_tree` over the JSON channel.
//!
//! A screen owns one handle for its split-only layout.  The first call seeds the
//! arena and returns every frame.  Ratio ticks and viewport resizes address the
//! same arena and return only the panes and dividers that moved.  The app keeps
//! the existing Swift geometry path for columns, rows, canvases, floating panes,
//! and styles the incremental tree cannot represent.

use crate::ERR_INVALID;
use cmux_layout_reducer::geometry::Rect;
use cmux_layout_reducer::layout_tree::{Changes, LayoutTree, TreeNode, TreeStyle};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

static TREES: LazyLock<Mutex<HashMap<String, LayoutTree>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub(crate) fn handles(operation: &[u8]) -> bool {
    operation.starts_with(b"layout_tree_")
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NewRequest {
    handle: String,
    #[serde(default)]
    root: Option<TreeNode>,
    viewport: Rect,
    style: TreeStyle,
}

#[derive(Deserialize)]
struct HandleRequest {
    handle: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RatioRequest {
    handle: String,
    split: String,
    ratio: f64,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ResizeRequest {
    handle: String,
    viewport: Rect,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SeedRequest {
    handle: String,
    #[serde(default)]
    root: Option<TreeNode>,
    viewport: Rect,
    style: TreeStyle,
}

#[derive(Serialize)]
struct PaneChange {
    pane: String,
    rect: Rect,
}

fn response(changes: Changes, tree: &LayoutTree) -> Result<Vec<u8>, i32> {
    let panes =
        changes.panes.into_iter().map(|(pane, rect)| PaneChange { pane, rect }).collect::<Vec<_>>();
    let ops = tree.last_ops();
    serde_json::to_vec(&json!({
        "panes": panes,
        "dividers": changes.dividers,
        "removedPanes": changes.removed_panes,
        "removedDividers": changes.removed_dividers,
        "generation": tree.generation(),
        "ops": {
            "visits": ops.visits,
            "minimumUpdates": ops.minimum_updates,
            "frameApplies": ops.frame_applies,
        },
    }))
    .map_err(|_| ERR_INVALID)
}

fn with_tree<T>(handle: &str, f: impl FnOnce(&mut LayoutTree) -> Result<T, i32>) -> Result<T, i32> {
    let mut trees = TREES.lock().map_err(|_| ERR_INVALID)?;
    let tree = trees.get_mut(handle).ok_or(ERR_INVALID)?;
    f(tree)
}

pub(crate) fn respond(operation: &[u8], request: &[u8]) -> Result<Vec<u8>, i32> {
    match operation {
        b"layout_tree_new" => {
            let request: NewRequest = serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            let (tree, changes) =
                LayoutTree::new(request.root.as_ref(), request.viewport, request.style)
                    .map_err(|_| ERR_INVALID)?;
            let mut trees = TREES.lock().map_err(|_| ERR_INVALID)?;
            if trees.contains_key(&request.handle) {
                return Err(ERR_INVALID);
            }
            let handle = request.handle;
            trees.insert(handle.clone(), tree);
            let tree = trees.get(&handle).ok_or(ERR_INVALID)?;
            response(changes, tree)
        }
        b"layout_tree_seed" => {
            let request: SeedRequest = serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            let (tree, changes) =
                LayoutTree::new(request.root.as_ref(), request.viewport, request.style)
                    .map_err(|_| ERR_INVALID)?;
            let mut trees = TREES.lock().map_err(|_| ERR_INVALID)?;
            if !trees.contains_key(&request.handle) {
                return Err(ERR_INVALID);
            }
            trees.insert(request.handle.clone(), tree);
            let tree = trees.get(&request.handle).ok_or(ERR_INVALID)?;
            response(changes, tree)
        }
        b"layout_tree_set_ratio" => {
            let request: RatioRequest = serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            with_tree(&request.handle, |tree| {
                let changes =
                    tree.set_ratio(&request.split, request.ratio).map_err(|_| ERR_INVALID)?;
                response(changes, tree)
            })
        }
        b"layout_tree_resize" => {
            let request: ResizeRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            with_tree(&request.handle, |tree| response(tree.resize(request.viewport), tree))
        }
        b"layout_tree_free" => {
            let request: HandleRequest =
                serde_json::from_slice(request).map_err(|_| ERR_INVALID)?;
            let removed = TREES.lock().map_err(|_| ERR_INVALID)?.remove(&request.handle).is_some();
            serde_json::to_vec(&json!({"removed": removed})).map_err(|_| ERR_INVALID)
        }
        _ => Err(ERR_INVALID),
    }
}

#[cfg(test)]
mod tests {
    use super::handles;

    #[test]
    fn owns_only_layout_tree_operations() {
        assert!(handles(b"layout_tree_new"));
        assert!(handles(b"layout_tree_set_ratio"));
        assert!(!handles(b"layout_model_tree"));
    }
}
