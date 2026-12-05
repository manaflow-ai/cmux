//! Pre-close JSON layout scoping, same-axis chain extraction, and retargeting.

use std::collections::{HashMap, HashSet};

use rusqlite::Connection;
use serde_json::{Value, json};

use super::{ChainCell, PaneChain};
use crate::state::closed_pane_split::SplitPane;

pub(in crate::state) enum ScopedLayout<'a> {
    Tree(&'a Value),
    /// Sole pane of a viewport column or row: omit cross-boundary `chain`.
    IsolatedLeaf,
}

pub(in crate::state) fn load_screen_rows(
    connection: &Connection,
    screen_id: &str,
) -> anyhow::Result<HashMap<String, Vec<String>>> {
    let mut stmt = connection.prepare(
        "SELECT column_id, row_id FROM resource_screen_rows
         WHERE screen_id = ?1 ORDER BY column_id, position",
    )?;
    let mut map: HashMap<String, Vec<String>> = HashMap::new();
    for entry in
        stmt.query_map([screen_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
    {
        let (column_id, row_id) = entry?;
        map.entry(column_id).or_default().push(row_id);
    }
    Ok(map)
}

pub(in crate::state) fn compat_split_ids(
    viewport: Option<&Value>,
    row_map: &HashMap<String, Vec<String>>,
) -> HashSet<String> {
    let mut ids = HashSet::new();
    if let Some(cols) = viewport.and_then(|v| v.get("columns")).and_then(Value::as_array) {
        ids.extend(cols.iter().skip(1).filter_map(|c| c.get("id")?.as_str().map(str::to_string)));
    }
    for rows in row_map.values() {
        ids.extend(rows.iter().skip(1).cloned());
    }
    ids
}

pub(in crate::state) fn scoped_layout_for_pane<'a>(
    layout: &'a Value,
    viewport: Option<&'a Value>,
    row_map: &HashMap<String, Vec<String>>,
    pane_id: &str,
) -> ScopedLayout<'a> {
    let wrap = |node: &'a Value| {
        if node["kind"] == "split" {
            ScopedLayout::Tree(node)
        } else {
            ScopedLayout::IsolatedLeaf
        }
    };
    if let Some(cols) = viewport
        .and_then(|v| v.get("columns"))
        .and_then(Value::as_array)
        .filter(|c| !c.is_empty())
    {
        let Some(col) =
            cols.iter().find(|c| c.get("layout").is_some_and(|n| json_contains_pane(n, pane_id)))
        else {
            return ScopedLayout::IsolatedLeaf;
        };
        let Some(col_layout) = col.get("layout") else { return ScopedLayout::IsolatedLeaf };
        let scoped = col
            .get("id")
            .and_then(Value::as_str)
            .and_then(|id| row_map.get(id))
            .filter(|r| r.len() >= 2)
            .and_then(|r| json_row_subtree(col_layout, r, pane_id))
            .unwrap_or(col_layout);
        return wrap(scoped);
    }
    if row_map.len() == 1
        && let Some(rows) = row_map.values().next().filter(|r| r.len() >= 2)
        && let Some(row_root) = json_row_subtree(layout, rows, pane_id)
    {
        return wrap(row_root);
    }
    ScopedLayout::Tree(layout)
}

pub(in crate::state) fn extract_chain(scoped_root: &Value, pane_id: &str) -> Option<PaneChain> {
    let mut path = Vec::new();
    if !json_path_to_leaf(scoped_root, pane_id, &mut path) {
        return None;
    }
    let parent = *path.last()?;
    let axis = match parent["direction"].as_str()? {
        "right" => "right",
        "down" => "down",
        _ => return None,
    };
    let mut top = parent;
    for ancestor in path.iter().rev().skip(1) {
        if ancestor["direction"].as_str() != Some(axis) {
            break;
        }
        top = *ancestor;
    }
    let mut flat = JsonFlatten { parent, axis, pane_id, cells: Vec::new(), index: None, sib: None };
    if !flat.visit(top, 1.0) {
        return None;
    }
    let index = flat.index?;
    let share = flat.cells.get(index)?.share;
    PaneChain { axis: axis.to_string(), share, index, cells: flat.cells, sibling_range: flat.sib? }
        .validate_and_normalize()
}

/// Replaces any closed pane ID in `placement["chain"]["cells"][*]["panes"]`,
/// even when `placement["neighbor"]` is not in `panes`.
pub(in crate::state) fn retarget_chain(
    placement: &mut Value,
    panes: &HashMap<String, SplitPane>,
) -> bool {
    let Some(cells) = placement
        .get_mut("chain")
        .and_then(|c| c.get_mut("cells"))
        .and_then(Value::as_array_mut)
    else {
        return false;
    };
    let mut changed = false;
    for cell in cells {
        let Some(entries) = cell.get_mut("panes").and_then(Value::as_array_mut) else { continue };
        for entry in entries {
            if let Some(split) = entry.as_str().and_then(|p| panes.get(p)) {
                *entry = json!(split.pane);
                changed = true;
            }
        }
    }
    changed
}

struct JsonFlatten<'a> {
    parent: &'a Value,
    axis: &'a str,
    pane_id: &'a str,
    cells: Vec<ChainCell>,
    index: Option<usize>,
    sib: Option<[usize; 2]>,
}

impl JsonFlatten<'_> {
    fn visit(&mut self, node: &Value, span: f64) -> bool {
        if !span.is_finite() || span <= 0.0 {
            return false;
        }
        if node["kind"] == "split" && node["direction"].as_str() == Some(self.axis) {
            let Some(r) = node["ratio"].as_f64().filter(|r| r.is_finite() && *r > 0.0 && *r < 1.0)
            else {
                return false;
            };
            let (first, second) = (&node["first"], &node["second"]);
            let (left, right) = (span * r, span * (1.0 - r));
            if std::ptr::eq(node, self.parent) {
                let is_target = |c: &Value| c["kind"] == "leaf" && c["pane"] == self.pane_id;
                if is_target(first) {
                    self.index = Some(self.cells.len());
                    self.cells.push(ChainCell { panes: vec![self.pane_id.into()], share: left });
                    let start = self.cells.len();
                    if !self.visit(second, right) {
                        return false;
                    }
                    self.sib = Some([start, self.cells.len()]);
                    return true;
                }
                if is_target(second) {
                    let start = self.cells.len();
                    if !self.visit(first, left) {
                        return false;
                    }
                    self.sib = Some([start, self.cells.len()]);
                    self.index = Some(self.cells.len());
                    self.cells.push(ChainCell { panes: vec![self.pane_id.into()], share: right });
                    return true;
                }
                return false;
            }
            return self.visit(first, left) && self.visit(second, right);
        }
        let mut panes = Vec::new();
        if !collect_json_panes(node, &mut panes) || panes.is_empty() {
            return false;
        }
        self.cells.push(ChainCell { panes, share: span });
        true
    }
}

fn json_contains_pane(node: &Value, pane_id: &str) -> bool {
    match node["kind"].as_str() {
        Some("leaf") => node["pane"].as_str() == Some(pane_id),
        Some("stack") => node["panes"]
            .as_array()
            .is_some_and(|ps| ps.iter().any(|p| p.as_str() == Some(pane_id))),
        Some("split") => {
            json_contains_pane(&node["first"], pane_id)
                || json_contains_pane(&node["second"], pane_id)
        }
        _ => false,
    }
}

fn json_row_subtree<'a>(layout: &'a Value, rows: &[String], pane_id: &str) -> Option<&'a Value> {
    if rows.len() < 2 || rows.iter().map(String::as_str).collect::<HashSet<_>>().len() != rows.len()
    {
        return None;
    }
    let mut node = layout;
    let mut subtrees = Vec::with_capacity(rows.len());
    for row_id in rows.iter().skip(1).rev() {
        if node["kind"] != "split"
            || node["direction"] != "down"
            || node["split"].as_str() != Some(row_id.as_str())
        {
            return None;
        }
        subtrees.push(&node["second"]);
        node = &node["first"];
    }
    subtrees.push(node);
    subtrees.into_iter().find(|t| json_contains_pane(t, pane_id))
}

fn json_path_to_leaf<'a>(node: &'a Value, pane_id: &str, path: &mut Vec<&'a Value>) -> bool {
    match node["kind"].as_str() {
        Some("leaf") => node["pane"].as_str() == Some(pane_id),
        Some("split") => {
            path.push(node);
            if json_path_to_leaf(&node["first"], pane_id, path)
                || json_path_to_leaf(&node["second"], pane_id, path)
            {
                return true;
            }
            path.pop();
            false
        }
        _ => false,
    }
}

fn collect_json_panes(node: &Value, out: &mut Vec<String>) -> bool {
    match node["kind"].as_str() {
        Some("leaf") => match node["pane"].as_str().filter(|s| !s.is_empty()) {
            Some(id) => {
                out.push(id.to_string());
                true
            }
            None => false,
        },
        Some("stack") => {
            let Some(panes) = node["panes"].as_array().filter(|p| !p.is_empty()) else {
                return false;
            };
            for p in panes {
                let Some(id) = p.as_str().filter(|s| !s.is_empty()) else { return false };
                out.push(id.to_string());
            }
            true
        }
        Some("split") => {
            collect_json_panes(&node["first"], out) && collect_json_panes(&node["second"], out)
        }
        _ => false,
    }
}
