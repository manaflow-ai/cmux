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

use std::collections::BTreeMap;
use std::path::Path;

use serde::Serialize;
use serde_json::{Value, json};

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

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).filter(|text| !text.is_empty()).map(str::to_owned)
}

/// The workspaces of `snapshot` (Home and ephemeral ones left out) and a
/// note on what stays behind (agent chats), if any.
pub fn read(snapshot: &Path) -> (Vec<Workspace>, Option<String>) {
    let readable = std::fs::metadata(snapshot).is_ok_and(|meta| meta.len() <= MAX_SNAPSHOT);
    let value = readable
        .then(|| std::fs::read(snapshot).ok())
        .flatten()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    match value {
        Some(value) => from_snapshot(&value),
        None => (Vec::new(), Some("the source's saved workspaces could not be read".into())),
    }
}

/// [`read`] of a parsed snapshot.
pub fn from_snapshot(snapshot: &Value) -> (Vec<Workspace>, Option<String>) {
    let personal = snapshot.get("personal");
    let group_names: BTreeMap<String, String> = personal
        .and_then(|personal| personal.get("groups"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|group| Some((text(group, "id")?, text(group, "name")?)))
        .collect();
    let group_of: BTreeMap<String, String> = personal
        .and_then(|personal| personal.get("workspaces"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|record| {
            let group = text(record, "group")?;
            Some((text(record, "workspace_key")?, group_names.get(&group)?.clone()))
        })
        .collect();
    let mut chats = 0usize;
    let mut out = Vec::new();
    let workspaces =
        snapshot.pointer("/tree/workspaces").and_then(Value::as_array).cloned().unwrap_or_default();
    for workspace in &workspaces {
        let kind = text(workspace, "kind").unwrap_or_default();
        if kind == "home" || kind == "ephemeral" {
            continue;
        }
        let Some(key) = text(workspace, "key") else { continue };
        let mut screens = Vec::new();
        for screen in workspace.get("screens").and_then(Value::as_array).into_iter().flatten() {
            let (built, screen_chats) = screen_of(screen);
            chats += screen_chats;
            if let Some(built) = built {
                screens.push(built);
            }
        }
        if screens.is_empty() {
            continue;
        }
        let name = text(workspace, "name")
            .or_else(|| text(workspace, "title"))
            .unwrap_or_else(|| "Workspace".into());
        out.push(Workspace {
            group: group_of.get(&key).cloned(),
            key,
            name,
            color: text(workspace, "color"),
            icon: text(workspace, "icon"),
            pinned: workspace.get("pinned").and_then(Value::as_bool).unwrap_or(false),
            screens,
        });
    }
    let note = (chats > 0).then(|| {
        format!(
            "{chats} agent chat{} stay in the other build: open both and use Move Sessions from Another cmux Build",
            if chats == 1 { "" } else { "s" }
        )
    });
    (out, note)
}

/// One screen's layout, and how many agent chats it held. `None` when it
/// has no terminal and no page.
fn screen_of(screen: &Value) -> (Option<Screen>, usize) {
    let panes: BTreeMap<u64, &Value> = screen
        .get("panes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|pane| Some((pane.get("id")?.as_u64()?, pane)))
        .collect();
    let mut chats = 0;
    let mut urls = Vec::new();
    let mut terminals = 0;
    for pane in panes.values() {
        for tab in pane.get("tabs").and_then(Value::as_array).into_iter().flatten() {
            match text(tab, "kind").as_deref() {
                Some("conversation") => chats += 1,
                Some("browser") => {
                    if let Some(url) = text(tab, "url")
                        .filter(|url| url.starts_with("https://") || url.starts_with("http://"))
                        && !urls.contains(&url)
                    {
                        urls.push(url);
                    }
                }
                Some("pty") | Some("terminal") => terminals += 1,
                _ => {}
            }
        }
    }
    // The main area: the columns that are not docks, side by side; else the
    // screen's layout.
    let columns: Vec<(&Value, f64)> = screen
        .get("columns")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|column| column.get("dock").is_none_or(Value::is_null))
        .filter_map(|column| {
            Some((
                column.get("layout")?,
                column.get("width").and_then(Value::as_f64).unwrap_or(1.0),
            ))
        })
        .collect();
    let mut layouts: Vec<(Value, f64)> = columns
        .into_iter()
        .filter_map(|(layout, width)| Some((node(layout, &panes)?, width)))
        .collect();
    if layouts.is_empty()
        && let Some(layout) = screen.get("layout").and_then(|layout| node(layout, &panes))
    {
        layouts.push((layout, 1.0));
    }
    if terminals == 0 && urls.is_empty() {
        return (None, chats);
    }
    let layout = side_by_side(layouts).unwrap_or_else(|| json!({"kind": "leaf"}));
    let cwd = first_cwd(&layout);
    (Some(Screen { name: text(screen, "name"), layout, cwd, urls }), chats)
}

/// Columns as right-hand splits, each ratio the share of what is left.
fn side_by_side(mut columns: Vec<(Value, f64)>) -> Option<Value> {
    let (last, last_width) = columns.pop()?;
    let mut node = last;
    let mut right_width = last_width.max(f64::EPSILON);
    while let Some((left, width)) = columns.pop() {
        let total = width + right_width;
        let ratio = (width / total).clamp(0.1, 0.9);
        node = json!({"kind": "split", "dir": "right", "ratio": ratio, "a": left, "b": node});
        right_width += width;
    }
    Some(node)
}

/// A snapshot layout node as a split tree node: a leaf is a
/// terminal in its pane's first terminal's folder (a pane of pages or chats
/// keeps its place as a terminal); a split keeps its direction and ratio.
fn node(layout: &Value, panes: &BTreeMap<u64, &Value>) -> Option<Value> {
    match layout.get("type").and_then(Value::as_str)? {
        "leaf" => {
            let pane = layout.get("pane").and_then(Value::as_u64).and_then(|id| panes.get(&id));
            let cwd = pane.and_then(|pane| {
                pane.get("tabs").and_then(Value::as_array)?.iter().find_map(|tab| {
                    matches!(text(tab, "kind").as_deref(), Some("pty") | Some("terminal"))
                        .then(|| text(tab, "cwd"))
                        .flatten()
                })
            });
            Some(match cwd {
                Some(cwd) => json!({"kind": "leaf", "cwd": cwd}),
                None => json!({"kind": "leaf"}),
            })
        }
        "split" => {
            let a = node(layout.get("a")?, panes);
            let b = node(layout.get("b")?, panes);
            match (a, b) {
                (Some(a), Some(b)) => {
                    let dir = match layout.get("dir").and_then(Value::as_str) {
                        Some("down") | Some("up") | Some("vertical") => "down",
                        _ => "right",
                    };
                    let ratio =
                        layout.get("ratio").and_then(Value::as_f64).unwrap_or(0.5).clamp(0.1, 0.9);
                    Some(json!({"kind": "split", "dir": dir, "ratio": ratio, "a": a, "b": b}))
                }
                (one, other) => one.or(other),
            }
        }
        _ => None,
    }
}

fn first_cwd(layout: &Value) -> Option<String> {
    match layout.get("kind").and_then(Value::as_str)? {
        "leaf" => text(layout, "cwd"),
        _ => layout.get("a").and_then(first_cwd).or_else(|| layout.get("b").and_then(first_cwd)),
    }
}

#[cfg(test)]
#[path = "workspaces_tests.rs"]
mod tests;
