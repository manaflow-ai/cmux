//! Wire JSON builders for viewport `columns` (`dock-columns-v1`, `pinned-dock-v1`) and
//! `screen.get` layout documents (`column.update`).

use crate::model::SplitNode;
use crate::v12_store::PersistedColumnDock;
use cmuxd_proto::SplitDirection;
use serde_json::{Value, json};
use std::collections::HashSet;

/// Build the `Screen.columns` JSON array for `list-workspaces`/`get-tree`.
/// Returns an empty `Vec` when no docked columns exist on the screen.
pub fn build_screen_columns_json(
    leaf_panes: &[(String, u64)],
    docks: &[PersistedColumnDock],
) -> Vec<Value> {
    if docks.is_empty() {
        return Vec::new();
    }
    let handle_by_pane: std::collections::HashMap<&str, u64> =
        leaf_panes.iter().map(|(id, h)| (id.as_str(), *h)).collect();
    let mut docked_panes = HashSet::new();
    let mut columns = Vec::new();
    let mut max_col_id = 0u64;

    for dock in docks {
        let Some(&pane_h) = handle_by_pane.get(dock.pane_id.as_str()) else {
            continue;
        };
        docked_panes.insert(dock.pane_id.as_str());
        max_col_id = max_col_id.max(dock.column_id);
        columns.push(json!({
            "id": dock.column_id,
            "width": dock.width,
            "layout": { "type": "leaf", "pane": pane_h },
            "dock": dock.dock_json(),
        }));
    }

    if columns.is_empty() {
        return Vec::new();
    }

    for (pane_id, pane_h) in leaf_panes {
        if docked_panes.contains(pane_id.as_str()) {
            continue;
        }
        max_col_id += 1;
        columns.push(json!({
            "id": max_col_id,
            "width": 1.0,
            "layout": { "type": "leaf", "pane": *pane_h },
        }));
    }
    columns
}

/// Build the `screen.get` layout document matching `DaemonConnection+ColumnUpdate.swift`.
pub fn build_screen_get_doc(
    screen_resource_id: &str,
    leaf_panes: &[(String, u64)],
    docks: &[PersistedColumnDock],
) -> Value {
    let handle_by_pane: std::collections::HashMap<&str, u64> =
        leaf_panes.iter().map(|(id, h)| (id.as_str(), *h)).collect();
    let mut docked_panes = HashSet::new();
    let mut columns = Vec::new();
    let mut max_col_id = 0u64;

    for dock in docks {
        let Some(&pane_h) = handle_by_pane.get(dock.pane_id.as_str()) else {
            continue;
        };
        docked_panes.insert(dock.pane_id.as_str());
        max_col_id = max_col_id.max(dock.column_id);
        columns.push(json!({
            "column_id": format!("col_{}", dock.column_id),
            "width": dock.width,
            "dock": dock.dock_json(),
            "root": {
                "kind": "leaf",
                "pane_id": format!("pane_{pane_h}"),
            },
        }));
    }

    for (pane_id, pane_h) in leaf_panes {
        if docked_panes.contains(pane_id.as_str()) {
            continue;
        }
        max_col_id += 1;
        columns.push(json!({
            "column_id": format!("col_{max_col_id}"),
            "width": 1.0,
            "root": {
                "kind": "leaf",
                "pane_id": format!("pane_{pane_h}"),
            },
        }));
    }

    json!({
        "screen": screen_resource_id,
        "layout": {
            "root": {
                "kind": "viewport",
                "columns": columns,
            }
        }
    })
}

/// Validate a dock `edge` value (`left` | `right` | `top` | `bottom`).
pub fn valid_dock_edge(edge: &str) -> bool {
    matches!(edge, "left" | "right" | "top" | "bottom")
}

/// Validate a dock `mode` value (`docked` | `inline` | `overlay`).
pub fn valid_dock_mode(mode: &str) -> bool {
    matches!(mode, "docked" | "inline" | "overlay")
}

/// Insert or update a docked column entry for `(screen_id, pane_id)`.
#[allow(clippy::too_many_arguments)]
pub fn upsert_screen_dock(
    screen_docks: &mut std::collections::HashMap<String, Vec<PersistedColumnDock>>,
    scr_id: &str,
    pane_id: &str,
    width: f64,
    edge: &str,
    mode: &str,
    role: Option<String>,
    pinned: bool,
) {
    let docks = screen_docks.entry(scr_id.to_string()).or_default();
    if let Some(existing) = docks.iter_mut().find(|d| d.pane_id == pane_id) {
        existing.width = width;
        existing.edge = edge.to_string();
        existing.mode = mode.to_string();
        existing.role = role;
        if pinned {
            existing.pinned = true;
        }
    } else {
        let next_id = docks.iter().map(|d| d.column_id).max().unwrap_or(0) + 1;
        docks.push(PersistedColumnDock {
            column_id: next_id,
            pane_id: pane_id.to_string(),
            width,
            edge: edge.to_string(),
            mode: mode.to_string(),
            role,
            permanent: false,
            pinned,
            allow_tabs: false,
        });
    }
}

/// Update `allow_tabs` on a docked column matching `(scr_id, col_id)`. Returns true if found.
pub fn update_dock_allow_tabs(
    screen_docks: &mut std::collections::HashMap<String, Vec<PersistedColumnDock>>,
    scr_id: &str,
    col_id: u64,
    allow_tabs: Option<bool>,
) -> bool {
    if let Some(docks) = screen_docks.get_mut(scr_id)
        && let Some(d) = docks.iter_mut().find(|d| d.column_id == col_id)
    {
        if let Some(v) = allow_tabs {
            d.allow_tabs = v;
        }
        return true;
    }
    false
}

/// Apply `set-column-dock` mutation to `screen_docks`. Returns `Err("dock-column-permanent")`
/// if trying to undock a pinned/permanent column, else `Ok((column_id, dock_json_or_null))`.
#[allow(clippy::too_many_arguments)]
pub fn apply_set_column_dock(
    screen_docks: &mut std::collections::HashMap<String, Vec<PersistedColumnDock>>,
    scr_id: &str,
    pane_id: &str,
    dock_flag: bool,
    edge: &str,
    mode: &str,
    role: Option<String>,
    pinned_req: Option<bool>,
) -> Result<(u64, Value), &'static str> {
    let docks = screen_docks.entry(scr_id.to_string()).or_default();
    if !dock_flag {
        if docks
            .iter()
            .any(|d| d.pane_id == pane_id && (d.pinned || d.permanent))
        {
            return Err("dock-column-permanent");
        }
        docks.retain(|d| d.pane_id != pane_id);
        return Ok((0, Value::Null));
    }
    if let Some(existing) = docks.iter_mut().find(|d| d.pane_id == pane_id) {
        existing.edge = edge.to_string();
        existing.mode = mode.to_string();
        existing.role = role;
        if pinned_req == Some(true) {
            existing.pinned = true;
        }
        Ok((existing.column_id, existing.dock_json()))
    } else {
        let next_id = docks.iter().map(|d| d.column_id).max().unwrap_or(0) + 1;
        let entry = PersistedColumnDock {
            column_id: next_id,
            pane_id: pane_id.to_string(),
            width: 0.32,
            edge: edge.to_string(),
            mode: mode.to_string(),
            role,
            permanent: false,
            pinned: pinned_req == Some(true),
            allow_tabs: false,
        };
        let dj = entry.dock_json();
        docks.push(entry);
        Ok((next_id, dj))
    }
}

/// Returns true if `(scr_id, pane_id)` is a pinned dock column.
pub fn is_pinned_dock_pane(
    screen_docks: &std::collections::HashMap<String, Vec<PersistedColumnDock>>,
    scr_id: &str,
    pane_id: &str,
) -> bool {
    screen_docks
        .get(scr_id)
        .is_some_and(|docks| docks.iter().any(|d| d.pane_id == pane_id && d.pinned))
}

/// Static capabilities genuinely implemented and verified by `cmuxd v2`.
/// Snapshot capabilities (`terminal-snapshot-v1`, `terminal-snapshot-history-v1`,
/// `terminal-snapshot-local-history-v1`) are appended dynamically in `build_v12_capabilities`
/// only when `cmuxd_term::host_snapshot_version() > 0` (`--features ghostty`).
pub const V12_CAPABILITIES: &[&str] = &[
    // 7 required by `cmux-tui/spec/gui-capabilities.json`
    "workspace-registry-v1",
    "viewport-splits-v1",
    "viewport-column-resize-v1",
    "layout-undo-v1",
    "view-attachment-lease-v1",
    "view-attachment-detach-v1",
    "attach-initial-size",
    // Production optional capabilities genuinely implemented by cmuxd v2
    "attach-frames-v1",
    "attach-identity-v1",
    "create-terminal-workspace-v1",
    "daemon-build-v1",
    "shared-sizing-v1",
    "open-device-kinds-v1",
    "attach-visibility-v1",
    "subscribe-scroll-on-attach-v1",
    "terminal-pending-sequence-v1",
    "terminal-color-overrides-v1",
    "send-key-v1",
    "send-typed-submit-v1",
    "conversation-tabs-v1",
    "agent-session-tabs-v1",
    "conversation-tab-split-v1",
    "page-tabs-v1",
    "page-tab-route-v1",
    "terminal-env-v1",
    "terminal-placement-env-v1",
    "terminal-shell-args-v1",
    "terminal-frontend-shell-integration-v1",
    "batch-close-v1",
    "notification-source-v1",
    "terminal-last-command-v1",
    "session-identity-v1",
    "launch-snapshot-v1",
    "launch-snapshot-flush-v1",
    "workspace-kind-v1",
    "tab-drag-v1",
    "dock-columns-v1",
    "edge-docks-v1",
    "dock-column-role-v1",
    "tab-column-respawn-v1",
    "pinned-dock-v1",
    "pinned-dock-alone-v1",
    "permanent-dock-v1",
];

/// Extract stable non-zero numeric handle from a `cmuxd-proto` ID (`ws-1` -> `1`, etc.).
pub fn numeric_handle(id: &str) -> u64 {
    if let Some(n) = id.rsplit('-').next().and_then(|s| s.parse::<u64>().ok())
        && n > 0
    {
        return n;
    }
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in id.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h.max(1)
}

/// Serialize a `SplitNode` layout tree into `CmuxNextDaemon` v12 wire JSON.
pub fn serialize_layout(node: &SplitNode, next_split_id: u64) -> Value {
    match node {
        SplitNode::Leaf(pane_id) => json!({
            "type": "leaf",
            "pane": numeric_handle(pane_id.as_str()),
        }),
        SplitNode::Split {
            direction,
            ratio_bps,
            first,
            second,
        } => {
            let dir = match direction {
                SplitDirection::Vertical => "right",
                SplitDirection::Horizontal => "down",
            };
            let ratio = (f64::from(*ratio_bps) / 10_000.0).clamp(0.1, 0.9);
            json!({
                "type": "split",
                "split": next_split_id,
                "split_id": format!("split_{next_split_id}"),
                "dir": dir,
                "ratio": ratio,
                "a": serialize_layout(first, next_split_id * 2),
                "b": serialize_layout(second, next_split_id * 2 + 1),
            })
        }
    }
}
