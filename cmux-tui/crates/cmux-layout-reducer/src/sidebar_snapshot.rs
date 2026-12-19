//! The saved sidebar a relaunch draws in its first frame: its rows' text
//! limits, their icon strings, the status block they keep, and what a
//! snapshot over its file's size limit keeps (every row compacted, then only
//! the first rows).
//!
//! Moved from cmux-next macOS `SidebarSnapshot.swift` (`workspaceIDs`,
//! `rowCount`, `compactingRows`, `keepingFirstRows`, `kind(_:)`) and
//! `SidebarWorkspaceSnapshot.swift` (`cut`, `compacted`, the icon encoding
//! and decoding, `Reported`). The snapshot here has the app's file format
//! (its Codable keys, camelCase, nil fields left out, dates as seconds since
//! 2001), so the app passes its value and reads one back. The app keeps the
//! Codable types (the file format) and the mapping from its live model's
//! types. It reaches these rules through `cmux_layout_reducer_json`
//! (`sidebar_snapshot`).

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use unicode_segmentation::UnicodeSegmentation;

/// The longest saved text: a row draws one truncated line of each.
pub const TEXT_LIMIT: usize = 200;
/// The most entries saved past the drawn ones' count.
pub const HIDDEN_ENTRY_LIMIT: usize = 999;
/// The saved icon of a row that showed a page's favicon or its globe.
pub const PAGE_ICON: &str = "page:";

/// `text` cut to `TEXT_LIMIT` characters (grapheme clusters, as Swift counts
/// them); None when empty.
pub fn cut(text: Option<&str>) -> Option<String> {
    let text = text.filter(|t| !t.is_empty())?;
    Some(match text.grapheme_indices(true).nth(TEXT_LIMIT) {
        Some((end, _)) => text[..end].to_owned(),
        None => text.to_owned(),
    })
}

// MARK: Snapshot

/// One saved row (`SidebarWorkspaceSnapshot`). The fields a compacted row
/// keeps are named; the rest ride in `rest` untouched.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Workspace {
    pub id: String,
    #[serde(rename = "machineID")]
    pub machine_id: String,
    pub title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind_brand: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon_tint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub row_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_status: Option<String>,
    /// The second line's facts, the status block, the progress bar.
    #[serde(flatten)]
    pub rest: Map<String, Value>,
}

impl Workspace {
    /// The row with only what places it: identity, title, icon, color, kind
    /// and Done fold.
    pub fn compacted(&self) -> Self {
        Self { rest: Map::new(), ..self.clone() }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Group {
    pub id: String,
    pub name: String,
    pub color: String,
    pub is_collapsed: bool,
    pub is_pinned: bool,
    pub workspaces: Vec<Workspace>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Node {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace: Option<Workspace>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<Group>,
}

impl Node {
    fn rows(&self) -> usize {
        if self.workspace.is_some() {
            1
        } else {
            self.group.as_ref().map_or(0, |g| g.workspaces.len())
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Section {
    pub nodes: Vec<Node>,
    /// machineID, machineName, machineKind, isCollapsed.
    #[serde(flatten)]
    pub rest: Map<String, Value>,
}

/// The saved sidebar (`SidebarSnapshot`); `rest` holds its profiles, the
/// active profile and `drawsDocument`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Snapshot {
    pub sections: Vec<Section>,
    #[serde(flatten)]
    pub rest: Map<String, Value>,
}

impl Snapshot {
    /// Every saved workspace id, in order.
    pub fn workspace_ids(&self) -> Vec<String> {
        self.nodes()
            .flat_map(|node| match (&node.workspace, &node.group) {
                (Some(ws), _) => vec![ws.id.clone()],
                (None, Some(group)) => group.workspaces.iter().map(|w| w.id.clone()).collect(),
                (None, None) => Vec::new(),
            })
            .collect()
    }

    /// How many workspace rows are saved.
    pub fn row_count(&self) -> usize {
        self.nodes().map(Node::rows).sum()
    }

    fn nodes(&self) -> impl Iterator<Item = &Node> {
        self.sections.iter().flat_map(|s| s.nodes.iter())
    }

    /// Every row reduced to what places it.
    pub fn compacting_rows(&self) -> Self {
        let mut copy = self.clone();
        for node in copy.sections.iter_mut().flat_map(|s| s.nodes.iter_mut()) {
            if let Some(ws) = node.workspace.as_mut() {
                *ws = ws.compacted();
            }
            if let Some(group) = node.group.as_mut() {
                for ws in &mut group.workspaces {
                    *ws = ws.compacted();
                }
            }
        }
        copy
    }

    /// The first `limit` rows in sidebar order; a group past the limit goes
    /// with its first rows.
    pub fn keeping_first_rows(&self, limit: i64) -> Self {
        let mut copy = self.clone();
        let mut left = usize::try_from(limit).unwrap_or(0);
        for section in &mut copy.sections {
            let mut kept = Vec::new();
            for node in std::mem::take(&mut section.nodes) {
                if left == 0 {
                    break;
                }
                if node.workspace.is_some() {
                    left -= 1;
                    kept.push(node);
                } else if let Some(mut group) = node.group {
                    group.workspaces.truncate(left);
                    left -= group.workspaces.len();
                    kept.push(Node { workspace: None, group: Some(group) });
                }
                // A node with neither: dropped, as Swift's loop drops it.
            }
            section.nodes = kept;
        }
        copy
    }
}

/// A saved machine kind name; anything else reads as local.
pub fn machine_kind(name: Option<&str>) -> &'static str {
    match name {
        Some("cloud") => "cloud",
        Some("ssh") => "ssh",
        Some("server") => "server",
        _ => "local",
    }
}

// MARK: Icons

/// A row's icon as the live row holds it (`WorkspaceIcon`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Icon {
    Symbol {
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tint: Option<String>,
    },
    Swatch {
        color: String,
    },
    Emoji {
        text: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        chip: Option<String>,
    },
    Favicon,
    Page {
        name: String,
    },
    PagePlaceholder,
}

/// A saved icon string and its tint.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SavedIcon {
    pub icon: Option<String>,
    pub tint: Option<String>,
}

/// The saved string of `icon`. `page_row` is whether the row is a page or
/// its focused tab is one: off one, a favicon is the workspace's own image,
/// saved as its loading symbol.
pub fn encode_icon(icon: Option<&Icon>, page_row: bool) -> SavedIcon {
    let (icon, tint) = match icon {
        None => (None, None),
        Some(Icon::Symbol { name, tint }) => (Some(format!("symbol:{name}")), tint.clone()),
        Some(Icon::Swatch { color }) => (Some(format!("swatch:{color}")), None),
        Some(Icon::Emoji { text, chip }) => (Some(format!("emoji:{text}")), chip.clone()),
        Some(Icon::Favicon) if !page_row => (Some("symbol:photo".to_owned()), None),
        Some(Icon::Page { name }) => (Some(format!("{PAGE_ICON}{name}")), None),
        Some(Icon::Favicon | Icon::PagePlaceholder) => (Some(PAGE_ICON.to_owned()), None),
    };
    SavedIcon { icon, tint }
}

/// The icon a saved string restores; None for an unknown one. Colors are
/// passed through as saved: the app drops one it does not know (a swatch of
/// an unknown color restores no icon).
pub fn decode_icon(value: &str, tint: Option<&str>) -> Option<Icon> {
    if value == PAGE_ICON {
        return Some(Icon::PagePlaceholder);
    }
    let (kind, rest) = value.split_once(':')?;
    let rest = rest.to_owned();
    let tint = tint.map(str::to_owned);
    match kind {
        "symbol" => Some(Icon::Symbol { name: rest, tint }),
        "swatch" => Some(Icon::Swatch { color: rest }),
        "emoji" => Some(Icon::Emoji { text: rest, chip: tint }),
        "page" => Some(Icon::Page { name: rest }),
        _ => None,
    }
}

// MARK: Status block

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub key: String,
    pub text: String,
}

/// A row's status block as the live row holds it (`SidebarWorkspaceStatus`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Status {
    #[serde(default)]
    pub entries: Vec<Entry>,
    #[serde(default)]
    pub log: Option<String>,
    #[serde(default)]
    pub log_level: Option<String>,
    #[serde(default)]
    pub progress_label: Option<String>,
}

impl Status {
    /// `SidebarWorkspaceStatus.isEmpty`.
    fn is_empty(&self) -> bool {
        self.entries.is_empty() && self.log.is_none() && self.progress_label.is_none()
    }
}

/// The saved status block (`SidebarWorkspaceSnapshot.Reported`, file keys).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reported {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub entries: Option<Vec<Entry>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hidden_entries: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_level: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress_label: Option<String>,
}

/// What a row saves of `status`: the `visible` drawn entries, each text cut,
/// how many more fold into "N more" (at most 999), the log line and the
/// progress label. None when it would restore nothing.
pub fn save_reported(status: &Status, visible: usize) -> Option<Reported> {
    let shown = status.entries.len().min(visible);
    let entries: Vec<Entry> = status
        .entries
        .iter()
        .take(shown)
        .map(|e| Entry {
            key: cut(Some(&e.key)).unwrap_or_default(),
            text: cut(Some(&e.text)).unwrap_or_default(),
        })
        .collect();
    let hidden = (status.entries.len() - shown).min(HIDDEN_ENTRY_LIMIT);
    let reported = Reported {
        entries: (!entries.is_empty()).then_some(entries),
        hidden_entries: (hidden > 0).then_some(hidden as i64),
        log: status.log.as_deref().and_then(|t| cut(Some(t))),
        log_level: status.log.as_ref().and(status.log_level.clone()),
        progress_label: cut(status.progress_label.as_deref()),
    };
    restore_reported(&reported).map(|_| reported)
}

/// The status block a saved one restores: blank entries stand for the folded
/// ones (clamped to 0...999); the log's level defaults to info. None when
/// empty.
pub fn restore_reported(reported: &Reported) -> Option<Status> {
    let mut entries = reported.entries.clone().unwrap_or_default();
    let hidden = reported.hidden_entries.unwrap_or(0).clamp(0, HIDDEN_ENTRY_LIMIT as i64);
    entries.extend(std::iter::repeat_n(Entry::default(), usize::try_from(hidden).unwrap_or(0)));
    let log_level = reported.log.as_ref().map(|_| {
        reported
            .log_level
            .clone()
            .filter(|l| LOG_LEVELS.contains(&l.as_str()))
            .unwrap_or_else(|| "info".to_owned())
    });
    let status = Status {
        entries,
        log: reported.log.clone(),
        log_level,
        // `SidebarWorkspaceStatus.init` trims the label; a blank one is none.
        progress_label: reported
            .progress_label
            .as_deref()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .map(str::to_owned),
    };
    (!status.is_empty()).then_some(status)
}

/// `SidebarWorkspaceStatus.LogLevel`'s raw values.
pub const LOG_LEVELS: [&str; 5] = ["info", "progress", "success", "warning", "error"];

// MARK: Request

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "rule", rename_all = "snake_case")]
pub enum Request {
    WorkspaceIds {
        snapshot: Snapshot,
    },
    RowCount {
        snapshot: Snapshot,
    },
    CompactRows {
        snapshot: Snapshot,
    },
    KeepFirstRows {
        snapshot: Snapshot,
        limit: i64,
    },
    Cut {
        texts: Vec<Option<String>>,
    },
    EncodeIcon {
        #[serde(default)]
        icon: Option<Icon>,
        #[serde(default)]
        page_row: bool,
    },
    DecodeIcon {
        value: String,
        #[serde(default)]
        tint: Option<String>,
    },
    SaveReported {
        status: Status,
        visible: usize,
    },
    RestoreReported {
        reported: Reported,
    },
    MachineKind {
        #[serde(default)]
        name: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(untagged)]
pub enum Reply {
    Ids { ids: Vec<String> },
    Count { count: usize },
    Snapshot { snapshot: Snapshot },
    Texts { texts: Vec<Option<String>> },
    SavedIcon(SavedIcon),
    Icon { icon: Option<Icon> },
    Reported { reported: Option<Reported> },
    Status { status: Option<Status> },
    MachineKind { kind: &'static str },
}

pub fn respond(request: Request) -> Reply {
    match request {
        Request::WorkspaceIds { snapshot } => Reply::Ids { ids: snapshot.workspace_ids() },
        Request::RowCount { snapshot } => Reply::Count { count: snapshot.row_count() },
        Request::CompactRows { snapshot } => {
            Reply::Snapshot { snapshot: snapshot.compacting_rows() }
        }
        Request::KeepFirstRows { snapshot, limit } => {
            Reply::Snapshot { snapshot: snapshot.keeping_first_rows(limit) }
        }
        Request::Cut { texts } => {
            Reply::Texts { texts: texts.iter().map(|t| cut(t.as_deref())).collect() }
        }
        Request::EncodeIcon { icon, page_row } => {
            Reply::SavedIcon(encode_icon(icon.as_ref(), page_row))
        }
        Request::DecodeIcon { value, tint } => {
            Reply::Icon { icon: decode_icon(&value, tint.as_deref()) }
        }
        Request::SaveReported { status, visible } => {
            Reply::Reported { reported: save_reported(&status, visible) }
        }
        Request::RestoreReported { reported } => {
            Reply::Status { status: restore_reported(&reported) }
        }
        Request::MachineKind { name } => Reply::MachineKind { kind: machine_kind(name.as_deref()) },
    }
}
