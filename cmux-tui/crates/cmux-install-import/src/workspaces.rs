//! The source's workspaces, read from its app daemon's launch snapshot
//! (`<state dir>/<session>/launch-snapshot.json`, written by the daemon on
//! every change), as what the target rebuilds: a name, look and group per
//! workspace, and per screen a split tree of terminals, each in its folder
//! (the CLI makes it with `pane split`), plus the pages its browser tabs
//! showed.
//!
//! A workspace registry cannot be copied as a file (it is bound to its daemon
//! session and the root's resource pepper), so the target rebuilds each
//! workspace. Agent chats belong to the source's acpmux: they stay there
//! (Move Sessions from Another cmux Build moves them while both run).

use std::collections::{HashMap, HashSet};
use std::path::Path;

use serde::Serialize;
use serde_json::{Map, Value};

/// Snapshots bigger than this are not read.
const MAX_SNAPSHOT: u64 = 256 * 1024 * 1024;

/// One workspace to rebuild.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Workspace {
    /// The source workspace's key: the ledger's record of it.
    pub key: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    pub pinned: bool,
    /// The sidebar group's name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    pub screens: Vec<Screen>,
}

/// One screen of a workspace.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Screen {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// A split tree: `{kind: leaf, cwd}` or `{kind: split, dir: right|down,
    /// ratio, a, b}` (`ratio`: `a`'s share).
    pub layout: Value,
    /// The first terminal's folder.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    /// http(s) pages the screen's browser tabs showed.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub urls: Vec<String>,
}

#[inline]
fn str_non_empty<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str).filter(|text| !text.is_empty())
}

fn leaf_value(cwd: Option<&str>) -> Value {
    let mut map = Map::with_capacity(if cwd.is_some() { 2 } else { 1 });
    map.insert("kind".to_owned(), Value::String("leaf".to_owned()));
    if let Some(cwd) = cwd {
        map.insert("cwd".to_owned(), Value::String(cwd.to_owned()));
    }
    Value::Object(map)
}

fn split_value(dir: &str, ratio: f64, a: Value, b: Value) -> Value {
    let mut map = Map::with_capacity(5);
    map.insert("kind".to_owned(), Value::String("split".to_owned()));
    map.insert("dir".to_owned(), Value::String(dir.to_owned()));
    map.insert(
        "ratio".to_owned(),
        serde_json::Number::from_f64(ratio).map_or(Value::Null, Value::Number),
    );
    map.insert("a".to_owned(), a);
    map.insert("b".to_owned(), b);
    Value::Object(map)
}

fn chats_note(chats: usize) -> Option<String> {
    (chats > 0).then(|| {
        format!(
            "{chats} agent {} stay in the source build (use Move Sessions to move them)",
            if chats == 1 { "chat" } else { "chats" }
        )
    })
}

/// The workspaces of `snapshot` (Home and ephemeral ones left out) and a
/// note on what stays behind (agent chats), if any.
pub fn read(snapshot: &Path) -> (Vec<Workspace>, Option<String>) {
    let readable = std::fs::metadata(snapshot).is_ok_and(|meta| meta.len() <= MAX_SNAPSHOT);
    let parsed = readable
        .then(|| std::fs::read(snapshot).ok())
        .flatten()
        .and_then(|bytes| from_slice(&bytes));
    match parsed {
        Some(result) => result,
        None => (Vec::new(), Some("the source's saved workspaces could not be read".into())),
    }
}

/// Streaming zero-DOM parse of launch-snapshot JSON bytes, skipping all unknown fields without
/// constructing a `serde_json::Value` tree.
pub(crate) fn from_slice(bytes: &[u8]) -> Option<(Vec<Workspace>, Option<String>)> {
    stream::from_slice(bytes)
}

/// [`read`] of a parsed snapshot.
pub fn from_snapshot(snapshot: &Value) -> (Vec<Workspace>, Option<String>) {
    let personal = snapshot.get("personal");
    let group_names: HashMap<&str, &str> = personal
        .and_then(|p| p.get("groups"))
        .and_then(Value::as_array)
        .map(|groups| {
            let mut map = HashMap::with_capacity(groups.len());
            for group in groups {
                if let (Some(id), Some(name)) =
                    (str_non_empty(group, "id"), str_non_empty(group, "name"))
                {
                    map.insert(id, name);
                }
            }
            map
        })
        .unwrap_or_default();
    let group_of: HashMap<&str, &str> = personal
        .and_then(|p| p.get("workspaces"))
        .and_then(Value::as_array)
        .map(|records| {
            let mut map = HashMap::with_capacity(records.len());
            for record in records {
                if let (Some(group), Some(ws_key)) =
                    (str_non_empty(record, "group"), str_non_empty(record, "workspace_key"))
                    && let Some(&group_name) = group_names.get(group)
                {
                    map.insert(ws_key, group_name);
                }
            }
            map
        })
        .unwrap_or_default();

    let mut chats = 0usize;
    let workspaces = snapshot
        .get("tree")
        .and_then(|tree| tree.get("workspaces"))
        .and_then(Value::as_array)
        .map_or(&[][..], Vec::as_slice);
    let mut out = Vec::with_capacity(workspaces.len());
    for workspace in workspaces {
        let kind = str_non_empty(workspace, "kind").unwrap_or_default();
        if kind == "home" || kind == "ephemeral" {
            continue;
        }
        let Some(key) = str_non_empty(workspace, "key") else { continue };
        let raw_screens =
            workspace.get("screens").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
        let mut screens = Vec::with_capacity(raw_screens.len());
        for screen in raw_screens {
            let (built, screen_chats) = screen_of(screen);
            chats = chats.saturating_add(screen_chats);
            if let Some(built) = built {
                screens.push(built);
            }
        }
        if screens.is_empty() {
            continue;
        }
        let name = str_non_empty(workspace, "name")
            .or_else(|| str_non_empty(workspace, "title"))
            .unwrap_or("Workspace");
        out.push(Workspace {
            group: group_of.get(key).map(|&g| g.to_owned()),
            key: key.to_owned(),
            name: name.to_owned(),
            color: str_non_empty(workspace, "color").map(str::to_owned),
            icon: str_non_empty(workspace, "icon").map(str::to_owned),
            pinned: workspace.get("pinned").and_then(Value::as_bool).unwrap_or(false),
            screens,
        });
    }
    (out, chats_note(chats))
}

/// Normalizes `(id, payload)` panes to strictly ascending `id` order with last-wins deduplication
/// (matching `BTreeMap::collect()`).
fn normalize_panes<T>(panes: &mut Vec<(u64, T)>) {
    if panes.len() <= 1 {
        return;
    }
    let strictly_increasing = panes.windows(2).all(|w| match w {
        [(a, _), (b, _)] => a < b,
        _ => true,
    });
    if strictly_increasing {
        return;
    }
    // Stable sort preserves last-wins order among duplicate IDs, then keep the last of each run.
    panes.sort_by_key(|(id, _)| *id);
    let len = panes.len();
    let mut write = 0usize;
    for read in 0..len {
        let is_last_of_key = match (panes.get(read), panes.get(read.saturating_add(1))) {
            (Some((a, _)), Some((b, _))) => a != b,
            _ => true,
        };
        if is_last_of_key {
            if write != read {
                panes.swap(write, read);
            }
            write = write.saturating_add(1);
        }
    }
    panes.truncate(write);
}

#[inline]
fn find_pane<T>(panes: &[(u64, T)], id: u64) -> Option<&T> {
    if panes.len() <= 8 {
        panes.iter().find(|(k, _)| *k == id).map(|(_, v)| v)
    } else {
        panes
            .binary_search_by_key(&id, |(k, _)| *k)
            .ok()
            .and_then(|idx| panes.get(idx))
            .map(|(_, v)| v)
    }
}

/// One screen's split tree and pages, and its agent chat count; none when it
/// has no terminal and no page.
fn screen_of(screen: &Value) -> (Option<Screen>, usize) {
    let raw_panes = screen.get("panes").and_then(Value::as_array).map_or(&[][..], Vec::as_slice);
    let mut panes: Vec<(u64, &Value)> = Vec::with_capacity(raw_panes.len());
    for pane in raw_panes {
        if let Some(id) = pane.get("id").and_then(Value::as_u64) {
            panes.push((id, pane));
        }
    }
    normalize_panes(&mut panes);

    let mut chats = 0usize;
    let mut urls: Vec<String> = Vec::new();
    let mut seen_urls: HashSet<&str> = HashSet::new();
    let mut terminals = 0usize;
    for (_, pane) in &panes {
        for tab in pane.get("tabs").and_then(Value::as_array).into_iter().flatten() {
            match str_non_empty(tab, "kind") {
                Some("conversation") => chats = chats.saturating_add(1),
                Some("browser") => {
                    if let Some(url) = str_non_empty(tab, "url")
                        .filter(|u| u.starts_with("https://") || u.starts_with("http://"))
                        && seen_urls.insert(url)
                    {
                        urls.push(url.to_owned());
                    }
                }
                Some("pty" | "terminal") => terminals = terminals.saturating_add(1),
                _ => {}
            }
        }
    }
    // The main area: the columns that are not docks, side by side; else the
    // screen's layout.
    let mut layouts: Vec<(Value, f64)> = Vec::new();
    if let Some(raw_columns) = screen.get("columns").and_then(Value::as_array) {
        for column in raw_columns {
            if !column.get("dock").is_none_or(Value::is_null) {
                continue;
            }
            let Some(layout) = column.get("layout") else { continue };
            let width = column.get("width").and_then(Value::as_f64).unwrap_or(1.0);
            if let Some(built) = node(layout, &panes) {
                layouts.push((built, width));
            }
        }
    }
    if layouts.is_empty()
        && let Some(layout) = screen.get("layout").and_then(|layout| node(layout, &panes))
    {
        layouts.push((layout, 1.0));
    }
    if terminals == 0 && urls.is_empty() {
        return (None, chats);
    }
    let layout = side_by_side(layouts).unwrap_or_else(|| leaf_value(None));
    let cwd = first_cwd(&layout).map(str::to_owned);
    (
        Some(Screen { name: str_non_empty(screen, "name").map(str::to_owned), layout, cwd, urls }),
        chats,
    )
}

/// Columns as right-hand splits, each ratio the share of what is left.
fn side_by_side(mut columns: Vec<(Value, f64)>) -> Option<Value> {
    let (last, last_width) = columns.pop()?;
    let mut node = last;
    let mut right_width = last_width.max(f64::EPSILON);
    while let Some((left, width)) = columns.pop() {
        let total = width + right_width;
        let ratio = (width / total).clamp(0.1, 0.9);
        node = split_value("right", ratio, left, node);
        right_width += width;
    }
    Some(node)
}

/// A snapshot layout node as a split tree node: a leaf is a
/// terminal in its pane's first terminal's folder (a pane of pages or chats
/// keeps its place as a terminal); a split keeps its direction and ratio.
fn node(layout: &Value, panes: &[(u64, &Value)]) -> Option<Value> {
    match layout.get("type").and_then(Value::as_str)? {
        "leaf" => {
            let pane = layout
                .get("pane")
                .and_then(Value::as_u64)
                .and_then(|id| find_pane(panes, id))
                .copied();
            let cwd = pane.and_then(|pane| {
                pane.get("tabs").and_then(Value::as_array)?.iter().find_map(|tab| {
                    matches!(str_non_empty(tab, "kind"), Some("pty" | "terminal"))
                        .then(|| str_non_empty(tab, "cwd"))
                        .flatten()
                })
            });
            Some(leaf_value(cwd))
        }
        "split" => {
            let a = node(layout.get("a")?, panes);
            let b = node(layout.get("b")?, panes);
            match (a, b) {
                (Some(a), Some(b)) => {
                    let dir = match layout.get("dir").and_then(Value::as_str) {
                        Some("down" | "up" | "vertical") => "down",
                        _ => "right",
                    };
                    let ratio =
                        layout.get("ratio").and_then(Value::as_f64).unwrap_or(0.5).clamp(0.1, 0.9);
                    Some(split_value(dir, ratio, a, b))
                }
                (one, other) => one.or(other),
            }
        }
        _ => None,
    }
}

fn first_cwd(layout: &Value) -> Option<&str> {
    match layout.get("kind").and_then(Value::as_str)? {
        "leaf" => str_non_empty(layout, "cwd"),
        _ => layout.get("a").and_then(first_cwd).or_else(|| layout.get("b").and_then(first_cwd)),
    }
}

#[path = "workspaces_stream.rs"]
mod stream;

#[cfg(test)]
#[path = "workspaces_tests.rs"]
mod tests;
