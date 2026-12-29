//! The right-click menus, built from the actions' placements (`SurfacePlan::context_menus`).
//!
//! No menu is a hand list: an action is in a menu exactly when it places itself there, so a menu
//! cannot drift from the catalog. A menu lists its groups in [`MENU_GROUPS`] order with a separator
//! between them and between rank hundreds inside a group; a folder ([`crate::tables::MENU_FOLDERS`])
//! collects its rows into one titled submenu after its group's rows, and a folder with one row
//! shows it inline. A few crowded menus keep only their essential rows at the top level and move
//! the rest into More ([`ESSENTIALS`]).
//!
//! The app reads the finished trees (`context_menu_trees` in the catalog JSON) and renders them
//! (`ActionRegistry.makeContextMenu`) with titles, shortcuts and enabled state.

use std::collections::{BTreeMap, HashMap, HashSet};

use crate::model::Placement;
use crate::tables::MENU_FOLDERS;

/// The semantic groups of a menu row, in menu order (`MenuGroup`).
pub const MENU_GROUPS: &[&str] = &[
    "edit",
    "navigate",
    "create",
    "reopen",
    "identity",
    "organize",
    "move",
    "layout",
    "connection",
    "inspect",
    "view",
    "reset",
    "close",
];

/// One entry of a generated menu (`ContextMenuEntry`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Entry {
    Action(&'static str),
    Separator,
    /// A submenu titled by the action, with the rows that name it as their parent.
    Submenu(&'static str, Vec<Entry>),
    /// A submenu with one item per value of the action's first enumeration argument.
    Choices(&'static str),
    /// A titled folder (`MenuFolder` id) of less used rows.
    Folder(&'static str, Vec<Entry>),
}

fn group_order(group: &str) -> usize {
    match group {
        "edit" => 0,
        "navigate" => 1,
        "create" => 2,
        "reopen" => 3,
        "identity" => 4,
        "organize" => 5,
        "move" => 6,
        "layout" => 7,
        "connection" => 8,
        "inspect" => 9,
        "view" => 10,
        "reset" => 11,
        "close" => 12,
        _ => MENU_GROUPS.len(),
    }
}

#[derive(Clone, Copy)]
struct Row {
    id: &'static str,
    placement: &'static Placement,
    index: usize,
}

/// Every placement of every action, by menu, in catalog order.
fn rows() -> BTreeMap<&'static str, Vec<Row>> {
    let mut rows: BTreeMap<&'static str, Vec<Row>> = BTreeMap::new();
    for (index, action) in crate::actions().enumerate() {
        for placement in action.surface_plan.context_menus {
            rows.entry(placement.context).or_default().push(Row {
                id: action.id,
                placement,
                index,
            });
        }
    }
    rows
}

fn row_entry(row: Row, children_by_parent: &HashMap<&'static str, Vec<Row>>) -> Entry {
    match row.placement.style {
        "choices" => Entry::Choices(row.id),
        "submenu" => {
            let children = children_by_parent.get(row.id).map(Vec::as_slice).unwrap_or_default();
            Entry::Submenu(row.id, entries_with_children(children, children_by_parent))
        }
        _ => Entry::Action(row.id),
    }
}

/// `rows` by group, rank and catalog order, with a separator between groups and between rank
/// hundreds inside a group.
fn entries_with_children(
    rows: &[Row],
    children_by_parent: &HashMap<&'static str, Vec<Row>>,
) -> Vec<Entry> {
    let mut sorted = rows.to_vec();
    sorted.sort_by_key(|r| (group_order(r.placement.group), r.placement.rank, r.index));
    let mut result = Vec::with_capacity(sorted.len());
    let mut last: Option<(usize, i64)> = None;
    for row in sorted {
        let section = (group_order(row.placement.group), row.placement.rank / 100);
        if last.is_some_and(|l| l != section) {
            result.push(Entry::Separator);
        }
        last = Some(section);
        result.push(row_entry(row, children_by_parent));
    }
    result
}

/// A top-level menu: the rows outside a folder, plus one row per folder after its group's rows,
/// in its group's last section. A folder with one row shows it inline.
fn top_level(rows: &[Row]) -> Vec<Entry> {
    let mut children_by_parent: HashMap<&'static str, Vec<Row>> = HashMap::new();
    let mut folder_members: HashMap<&'static str, Vec<Row>> = HashMap::new();
    let mut plain_roots: Vec<Row> = Vec::with_capacity(rows.len());
    for &row in rows {
        if let Some(parent) = row.placement.parent {
            children_by_parent.entry(parent).or_default().push(row);
        } else if let Some(folder) = row.placement.folder {
            folder_members.entry(folder).or_default().push(row);
        } else {
            plain_roots.push(row);
        }
    }
    // (group, folder flag, rank, index, band, entry)
    let mut items: Vec<(usize, u8, i64, usize, i64, Entry)> =
        Vec::with_capacity(plain_roots.len() + folder_members.len());
    let mut last_band: HashMap<usize, i64> = HashMap::new();
    let mut add_row = |row: Row, items: &mut Vec<_>| {
        let band = row.placement.rank / 100;
        let group = group_order(row.placement.group);
        last_band
            .entry(group)
            .and_modify(|current| *current = (*current).max(band))
            .or_insert(band);
        items.push((
            group,
            0,
            row.placement.rank,
            row.index,
            band,
            row_entry(row, &children_by_parent),
        ));
    };
    for row in plain_roots {
        add_row(row, &mut items);
    }
    let mut folders: Vec<(usize, usize, &'static str, Vec<Row>)> = Vec::new();
    for (index, folder) in MENU_FOLDERS.iter().enumerate() {
        let Some(members) = folder_members.remove(folder.id) else { continue };
        match members.as_slice() {
            [] => {}
            [only] => add_row(*only, &mut items),
            _ => folders.push((index, group_order(folder.group), folder.id, members)),
        }
    }
    for (index, group, folder, members) in folders {
        let band = last_band.get(&group).copied().unwrap_or(0);
        items.push((
            group,
            1,
            index as i64,
            index,
            band,
            Entry::Folder(folder, entries_with_children(&members, &children_by_parent)),
        ));
    }
    items.sort_by_key(|item| (item.0, item.1, item.2, item.3));
    let mut result = Vec::with_capacity(items.len());
    let mut last: Option<(usize, i64)> = None;
    for item in items {
        let section = (item.0, item.4);
        if last.is_some_and(|l| l != section) {
            result.push(Entry::Separator);
        }
        last = Some(section);
        result.push(item.5);
    }
    result
}

/// A choices row that always ends with this action, so its submenu shows with no choices too:
/// Move to Group lists the groups, then New Group; Add Tab to Group lists the tab groups it can
/// join, then Add Tab to New Group, so a tab with no other group to join still opens it (Leo
/// 2026-11-30, ask-19154153e8: "you cant group horizontal tabs. this seems like a miss").
pub const CHOICE_TRAILERS: &[(&str, &str)] =
    &[("moveWorkspaceToGroup", "workspace.moveToNewGroup"), ("tabGroup.addTab", "tabGroup.create")];

/// The trailer of the choices row `id`, if it has one.
pub fn choice_trailer(id: &str) -> Option<&'static str> {
    match id {
        "moveWorkspaceToGroup" => Some("workspace.moveToNewGroup"),
        "tabGroup.addTab" => Some("tabGroup.create"),
        _ => None,
    }
}

/// Every action id `entries` reference, submenus, folders and choice trailers included.
pub fn referenced_ids(entries: &[Entry]) -> Vec<&'static str> {
    let mut ids = Vec::new();
    for entry in entries {
        match entry {
            Entry::Action(id) => ids.push(*id),
            Entry::Separator => {}
            Entry::Submenu(id, children) => {
                ids.push(*id);
                ids.extend(referenced_ids(children));
            }
            Entry::Choices(id) => {
                ids.push(*id);
                ids.extend(choice_trailer(id));
            }
            Entry::Folder(_, children) => ids.extend(referenced_ids(children)),
        }
    }
    ids
}

/// `entries` without the `hidden` rows, inside folders too; a folder left with no row goes.
pub fn removing(hidden: &HashSet<&str>, entries: &[Entry]) -> Vec<Entry> {
    let mut result = Vec::new();
    for entry in entries {
        match entry {
            Entry::Action(id) | Entry::Choices(id) => {
                if !hidden.contains(id) {
                    result.push(entry.clone());
                }
            }
            Entry::Separator => result.push(Entry::Separator),
            Entry::Submenu(id, children) => {
                if !hidden.contains(id) {
                    result.push(Entry::Submenu(id, removing(hidden, children)));
                }
            }
            Entry::Folder(folder, children) => {
                let kept = removing(hidden, children);
                if kept.iter().any(|e| *e != Entry::Separator) {
                    result.push(Entry::Folder(folder, kept));
                }
            }
        }
    }
    result
}

/// The few rows a crowded menu keeps at its top level (`ContextMenuEssentials.Rows`).
pub struct Essentials {
    /// The top-level rows, in order.
    pub top: &'static [Entry],
    /// The group rows: one top-level section after `top`, between separators.
    pub group: &'static [Entry],
    pub close: &'static [&'static str],
    /// The rows after the close rows, behind a separator (Chrome's Reopen Closed Tab).
    pub tail: &'static [&'static str],
    /// Top-level folders just above More: the menu's Copy ▸.
    pub before_more: &'static [Entry],
    /// When set, More holds exactly these rows (those the menu places and does not show
    /// elsewhere), flat, and every other row of the menu is left out (the palette and the CLI
    /// keep them). The menu is then two levels at most: a top-level folder keeps
    /// only its plain rows (#66977). `None` moves every other row into More, as before.
    pub more: Option<&'static [Entry]>,
}

use Entry::{Action as A, Choices as C, Separator as S};

/// The crowded menus (Leo 2026-10-11: the workspace menu's twelve rows were "overwhelming"):
/// each keeps only its curated everyday rows at the top level (`more: Some(&[])` drops the
/// catch-all More ▸ dumpster; every trimmed action stays reachable in the command palette and
/// CLI). The close rows end the menu after a separator. The group rows stay at the top level in
/// their own section (Lawrence 2026-10-14: "my groups UI is lost").
#[rustfmt::skip]
pub const ESSENTIALS: &[(&str, Essentials)] = &[
    // The app shows one Chief action above Restore, based on sidebar visibility.
    ("sidebarBackground", Essentials {
        top: &[A("newWorkspaceGroup"), Entry::Folder("group", Vec::new()), Entry::Folder("sort", Vec::new())],
        group: &[],
        close: &[],
        tail: &["workspace.restoreArchived"],
        before_more: &[A("sidebar.home.remove"), A("sidebar.home.add")],
        more: Some(&[]),
    }),
    // Menu Redesign: everyday workspace actions at the top, no Copy ▸ IDs, no Ask Chief / New
    // Workspace Below, and no More ▸ dumpster (`more: Some(&[])`). `palette.resetWorkspaceColor`
    // stays in `top` so `MenuIdentityHeader.clearActions` still wires the No Color swatch and
    // removes the row before display; `workspace.duplicate` and `notifications.dismissHighlight`
    // are promoted cleanly to the top level, and Copy Link sits inline above Archive/Close.
    // Edit and Clear Workspace Description sit with Rename: the app's identity header takes them
    // into its Description field (`WORKSPACE_IDENTITY_HEADER`), as classic's row menu offered them.
    ("workspaceRow", Essentials {
        top: &[A("renameWorkspace"), A("editWorkspaceDescription"), A("palette.clearWorkspaceDescription"),
               C("palette.workspaceColor"), A("palette.resetWorkspaceColor"),
               A("palette.toggleWorkspacePin"), A("palette.markWorkspaceRead"),
               A("palette.markWorkspaceUnread"), A("workspace.duplicate"),
               A("notifications.dismissHighlight")],
        group: &[C("moveWorkspaceToGroup"), C("workspace.moveToSpace"), A("groupSelectedWorkspaces"),
                 A("removeWorkspaceFromGroup")],
        close: &["workspace.toggleArchive", "closeWorkspace"],
        tail: &[],
        before_more: &[A("palette.copyWorkspaceLink")],
        more: Some(&[]),
    }),
    // Menu Redesign: concise tab menu with no Copy ▸ IDs, no 12-direction Move ▸, and no More ▸
    // dumpster (`more: Some(&[])`). Connected Devices… shows only while another device views the
    // tab's terminal; Add Tab to Group ends with New Tab Group via `CHOICE_TRAILERS`.
    ("tab", Essentials {
        top: &[A("newTab.toRight"), A("palette.forkAgentConversation"),
               A("duplicateTab"), A("reloadTab"), A("renameTab"),
               A("palette.toggleTabPin"), A("toggleTabAudioMute"), A("terminal.connectedDevices")],
        group: &[A("tabGroup.create"), C("tabGroup.addTab"), A("tabGroup.removeTab"), A("tab.moveToNewWindow")],
        close: &["closeTab", "closeOtherTabsInPane", "closeTabsToRight"],
        tail: &[],
        before_more: &[A("palette.copySurfaceLink")],
        more: Some(&[]),
    }),
    // Menu Redesign: 7 everyday pane rows with no 40-row New ▸ matrix, no Split Left/Up, no
    // Swap/Move ▸, and no More ▸ dumpster (`more: Some(&[])`). Copy Pane Link sits inline above
    // Close Pane, matching Copy Workspace Link and Copy Tab Link.
    ("pane", Essentials {
        top: &[A("splitRight"), A("splitDown"), S, A("toggleSplitZoom"), A("equalizeSplits"), A("renamePane"), S],
        group: &[],
        close: &["closePane"],
        tail: &[],
        before_more: &[A("palette.copyPaneLink")],
        more: Some(&[]),
    }),
];

/// The menus opened on one of several selected rows, as Chrome's menu on several selected tabs
/// (Leo 2026-10-20). Their rows act on every selected row and say so.
#[rustfmt::skip]
pub const SELECTION_ESSENTIALS: &[(&str, Essentials)] = &[
    // The color row and `palette.resetWorkspaceColor` become the header's swatches (No Color
    // included), coloring every selected row. No New Workspace Below and no More ▸ dumpster.
    ("workspaceRow", Essentials {
        top: &[C("palette.workspaceColor"), A("palette.resetWorkspaceColor"), A("groupSelectedWorkspaces"), S,
               A("workspace.duplicate"), Entry::Folder("move", Vec::new()), A("palette.toggleWorkspacePin"),
               A("workspace.toggleAudioMute"), S],
        group: &[],
        close: &["workspace.toggleArchive", "closeWorkspace", "palette.closeOtherWorkspaces", "palette.closeWorkspacesBelow"],
        tail: &["reopenClosedWorkspace"],
        before_more: &[],
        more: Some(&[]),
    }),
];

/// The workspace row's rows that the macOS app's `MenuIdentityHeader` folds into the one header
/// at the top of the menu: Rename and the description rows become its Name and Description fields,
/// the color rows its swatches. A menu's row cap counts them as that one header row.
pub const WORKSPACE_IDENTITY_HEADER: &[&str] = &[
    "renameWorkspace",
    "editWorkspaceDescription",
    "palette.clearWorkspaceDescription",
    "palette.workspaceColor",
    "palette.resetWorkspaceColor",
];

/// Retained as empty after the Menu Redesign removed the workspace `More ▸` dumpster.
#[rustfmt::skip]
pub const WORKSPACE_MORE: &[Entry] = &[];

/// The most rows a folder inside More may have and still show as a section of More rather than a
/// submenu of its own (Leo 2026-10-20: flatten "More ›"; a longer folder stays one submenu so More
/// fits a laptop screen).
pub const INLINE_FOLDER_LIMIT: usize = 8;

/// A listed folder as the menu's own folder of that kind, with its rows (`flat`: only its plain
/// rows and separators, so it opens no submenu of its own); other rows as listed.
fn generated(entry: &Entry, entries: &[Entry], flat: bool) -> Option<Entry> {
    let Entry::Folder(folder, _) = entry else { return Some(entry.clone()) };
    let children = entries.iter().find_map(|e| match e {
        Entry::Folder(f, children) if f == folder => Some(children.clone()),
        _ => None,
    })?;
    if !flat {
        return Some(Entry::Folder(folder, children));
    }
    let plain = collapsing_separators(
        children.into_iter().filter(|e| matches!(e, Entry::Action(_) | Entry::Separator)).collect(),
    );
    (!plain.is_empty()).then_some(Entry::Folder(folder, plain))
}

/// More's top-level folders with at most [`INLINE_FOLDER_LIMIT`] rows as sections. Copy ▸ stays
/// one submenu wherever it is.
fn inlining_short_folders(entries: Vec<Entry>) -> Vec<Entry> {
    let mut result = Vec::new();
    for entry in entries {
        match entry {
            Entry::Folder(folder, children)
                if folder != "copy" && referenced_ids(&children).len() <= INLINE_FOLDER_LIMIT =>
            {
                result.push(Entry::Separator);
                result.extend(children);
                result.push(Entry::Separator);
            }
            other => result.push(other),
        }
    }
    result
}

/// `entries` with one separator between sections, none at the ends, inside folders too.
fn collapsing_separators(entries: Vec<Entry>) -> Vec<Entry> {
    let mut result: Vec<Entry> = Vec::new();
    for entry in entries {
        match entry {
            Entry::Separator => {
                if result.last().is_some_and(|last| *last != Entry::Separator) {
                    result.push(Entry::Separator);
                }
            }
            Entry::Folder(folder, children) => {
                result.push(Entry::Folder(folder, collapsing_separators(children)));
            }
            other => result.push(other),
        }
    }
    while result.last() == Some(&Entry::Separator) {
        result.pop();
    }
    result
}

/// `entries` (a whole generated menu) as its essential rows, its group section, More, and its
/// close rows. A listed row the menu does not place is left out; a listed folder is the menu's
/// generated folder of that kind (left out when the menu has none).
fn apply(rows: &Essentials, entries: Vec<Entry>) -> Vec<Entry> {
    let placed: HashSet<&str> = referenced_ids(&entries).into_iter().collect();
    let keep = |entry: &Entry| {
        referenced_ids(std::slice::from_ref(entry)).iter().all(|id| placed.contains(id))
    };
    let flat = rows.more.is_some();
    let top: Vec<Entry> =
        rows.top.iter().filter_map(|e| generated(e, &entries, flat)).filter(keep).collect();
    let group: Vec<Entry> = rows.group.iter().filter(|e| keep(e)).cloned().collect();
    let close: Vec<&str> = rows.close.iter().copied().filter(|id| placed.contains(id)).collect();
    let tail: Vec<&str> = rows.tail.iter().copied().filter(|id| placed.contains(id)).collect();
    let before_more: Vec<Entry> =
        rows.before_more.iter().filter_map(|e| generated(e, &entries, flat)).filter(keep).collect();
    // referenced_ids counts a choices row's trailer, so More drops New Group with Move to Group.
    let mut shown: HashSet<&str> = HashSet::new();
    for list in [&top, &group, &before_more] {
        shown.extend(referenced_ids(list));
    }
    shown.extend(close.iter().copied());
    shown.extend(tail.iter().copied());
    let rest = match rows.more {
        Some(list) => {
            let listed: Vec<Entry> = list.iter().filter(|e| keep(e)).cloned().collect();
            collapsing_separators(removing(&shown, &listed))
        }
        None => collapsing_separators(inlining_short_folders(removing(&shown, &entries))),
    };
    let more: Vec<Entry> =
        if rest.is_empty() { Vec::new() } else { vec![Entry::Folder("more", rest)] };
    let group_section: Vec<Entry> = if group.is_empty() {
        Vec::new()
    } else {
        std::iter::once(S).chain(group).chain(std::iter::once(S)).collect()
    };
    let mut lower = before_more;
    lower.extend(more);
    let top_ends_in_separator = group_section.last().or(top.last()) == Some(&S);
    let more_section: Vec<Entry> = if lower.is_empty() || !close.is_empty() || top_ends_in_separator
    {
        lower
    } else {
        std::iter::once(S).chain(lower).collect()
    };
    let mut result = top;
    result.extend(group_section);
    result.extend(more_section);
    for list in [close, tail] {
        if !list.is_empty() {
            result.push(S);
            result.extend(list.into_iter().map(A));
        }
    }
    collapsing_separators(result)
}

fn essentials<'a>(table: &'a [(&str, Essentials)], context: &str) -> Option<&'a Essentials> {
    table.iter().find(|(c, _)| *c == context).map(|(_, e)| e)
}

/// One generated menu: its entries, and the menu opened on one of several selected rows when it
/// has its own.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Menu {
    pub context: &'static str,
    pub entries: Vec<Entry>,
    pub selection: Option<Vec<Entry>>,
}

/// Every generated menu, by context name (`ActionMenuContext` raw value), in name order.
pub fn menus() -> Vec<Menu> {
    let rows = rows();
    let mut contexts: Vec<&'static str> = rows.keys().copied().collect();
    for (context, _) in SELECTION_ESSENTIALS {
        if !contexts.contains(context) {
            contexts.push(context);
        }
    }
    contexts.sort_unstable();
    contexts
        .into_iter()
        .map(|context| {
            let menu_rows = rows.get(context).map_or(&[][..], Vec::as_slice);
            let generated = top_level(menu_rows);
            let entries = if menu_rows.is_empty() {
                Vec::new()
            } else if let Some(rows) = essentials(ESSENTIALS, context) {
                apply(rows, generated.clone())
            } else {
                generated.clone()
            };
            let selection =
                essentials(SELECTION_ESSENTIALS, context).map(|rows| apply(rows, generated));
            Menu { context, entries, selection }
        })
        .collect()
}

/// One entry as the catalog JSON writes it: `"-"` for a separator, else an object with one of
/// `action`, `choices`, `submenu` or `folder`, and `children` for the last two.
pub fn entry_json(entry: &Entry) -> serde_json::Value {
    use serde_json::json;
    match entry {
        Entry::Separator => json!("-"),
        Entry::Action(id) => json!({ "action": id }),
        Entry::Choices(id) => json!({ "choices": id }),
        Entry::Submenu(id, children) => {
            json!({ "submenu": id, "children": entries_json(children) })
        }
        Entry::Folder(folder, children) => {
            json!({ "folder": folder, "children": entries_json(children) })
        }
    }
}

pub fn entries_json(entries: &[Entry]) -> Vec<serde_json::Value> {
    entries.iter().map(entry_json).collect()
}

/// `context_menu_trees` in the catalog JSON: per menu (context raw value) its `entries` and, for a
/// menu with its own several-rows menu, `selection`.
pub fn trees_json() -> serde_json::Value {
    let mut trees = serde_json::Map::new();
    for menu in menus() {
        let mut row = serde_json::Map::new();
        row.insert("entries".into(), entries_json(&menu.entries).into());
        if let Some(selection) = &menu.selection {
            row.insert("selection".into(), entries_json(selection).into());
        }
        trees.insert(menu.context.into(), row.into());
    }
    trees.into()
}
