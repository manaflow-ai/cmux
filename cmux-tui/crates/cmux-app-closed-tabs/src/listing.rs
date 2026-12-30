//! Every machine's closed items as one list (`DaemonClosedHistory`, DaemonClosedHistory.swift):
//! newest first across machines, looked up by id or by group, and Cmd-Shift-T's pick with the
//! owner facts it reads.

use crate::item::{ClosedItem, Kind};
use crate::records;
use cmux_window_rules::closed::{Owner, OwnerFacts};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};

/// One connected machine's daemon as the closed history reads it.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Machine {
    /// Its machine id (`DaemonService.machineID`; this Mac's is `local`).
    pub machine: String,
    /// This Mac's daemon (`DaemonService.isLocal`).
    pub local: bool,
    /// Its store serves the state resources, so it records closed history
    /// (`DaemonStore.servesStateResources`).
    pub serves: bool,
    /// Its mirrored closed items (`DaemonStore.closedItems`), in the daemon's order.
    pub items: Vec<ClosedItem>,
    /// The window of this app that lists each of its live workspaces, by workspace resource id
    /// (`DaemonStore.workspace(resourceID:)` then `WindowRegistry.owner(of:)`). A workspace that is
    /// not live, or that no window lists, is absent.
    pub workspace_windows: BTreeMap<String, String>,
}

/// One item with the machine whose daemon recorded it (`DaemonClosedHistory.Entry`), by place:
/// `machine` indexes the machines, `item` that machine's items.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EntryRef {
    pub machine: usize,
    pub item: usize,
}

/// An entry resolved against its machines.
#[derive(Clone, Copy, Debug)]
pub struct Entry<'a> {
    pub at: EntryRef,
    pub machine: &'a Machine,
    pub item: &'a ClosedItem,
}

/// Every serving machine's items of `kinds`, newest first; items closed at the same time keep
/// machine order, then the daemon's order (a stable sort, as Swift's `sorted` is).
pub fn entries<'a>(machines: &'a [Machine], kinds: &[Kind]) -> Vec<Entry<'a>> {
    let mut kind_mask = 0u8;
    for &kind in kinds {
        kind_mask |= kind.bit();
    }
    if kind_mask == 0 {
        return Vec::new();
    }
    let total: usize =
        machines.iter().filter(|machine| machine.serves).map(|machine| machine.items.len()).sum();
    let mut all: Vec<Entry<'a>> = Vec::with_capacity(total);
    for (m, machine) in machines.iter().enumerate() {
        if !machine.serves {
            continue;
        }
        for (i, item) in machine.items.iter().enumerate() {
            if (kind_mask & item.kind.bit()) != 0 {
                all.push(Entry { at: EntryRef { machine: m, item: i }, machine, item });
            }
        }
    }
    all.sort_unstable_by_key(|entry| {
        (std::cmp::Reverse(entry.item.closed_at_ms), entry.at.machine, entry.at.item)
    });
    all
}

/// [`entries`] of every kind.
pub fn all_entries(machines: &[Machine]) -> Vec<Entry<'_>> {
    entries(machines, &Kind::ALL)
}

/// True when some machine records closed history (`isServed`).
pub fn is_served(machines: &[Machine]) -> bool {
    machines.iter().any(|machine| machine.serves)
}

/// The newest entry with item id `id` on any serving machine (`entry(_:in:)`).
pub fn entry<'a>(machines: &'a [Machine], id: &str) -> Option<Entry<'a>> {
    let mut best: Option<Entry<'a>> = None;
    for (m, machine) in machines.iter().enumerate() {
        if !machine.serves {
            continue;
        }
        for (i, item) in machine.items.iter().enumerate() {
            if item.id == id && best.is_none_or(|b| item.closed_at_ms > b.item.closed_at_ms) {
                best = Some(Entry { at: EntryRef { machine: m, item: i }, machine, item });
            }
        }
    }
    best
}

/// The newest recorded delete of personal workspace group `id` (`groupEntry`): Ungroup and
/// Delete Group record the group as a workspace item.
pub fn group_entry<'a>(machines: &'a [Machine], id: &str) -> Option<Entry<'a>> {
    let mut best: Option<Entry<'a>> = None;
    for (m, machine) in machines.iter().enumerate() {
        if !machine.serves {
            continue;
        }
        for (i, item) in machine.items.iter().enumerate() {
            if item.kind == Kind::Workspace
                && item.group.as_ref().is_some_and(|group| group.id == id)
                && best.is_none_or(|b| item.closed_at_ms > b.item.closed_at_ms)
            {
                best = Some(Entry { at: EntryRef { machine: m, item: i }, machine, item });
            }
        }
    }
    best
}

/// The app's windows as the registry knows them: whether each is open, by window id.
pub type Registry = BTreeMap<String, bool>;

/// Who owns `entry` for Cmd-Shift-T (`ownerFacts`, decision 1, reopen-closed.md 4): the window
/// record a close left names one of this app's windows (on this Mac's daemon only), as the
/// registry knows it; else the window that lists its workspace. `installs`: this install's ids.
pub fn owner_facts(entry: &Entry<'_>, installs: &[String], registry: &Registry) -> OwnerFacts {
    let recorded = if entry.machine.local {
        entry.item.window.as_deref().and_then(|window| records::window_id(window, installs))
    } else {
        None
    };
    let workspace_window = entry
        .item
        .workspace_id
        .as_deref()
        .and_then(|workspace| entry.machine.workspace_windows.get(workspace))
        .cloned();
    OwnerFacts {
        kind: entry.item.kind.rules_kind(),
        local: entry.machine.local,
        recorded_open: recorded.as_deref().and_then(|window| registry.get(window).copied()),
        recorded_window: recorded,
        workspace_window,
        // The window registry here knows no shown workspace: the record decides.
        shown_here: false,
    }
}

/// Zero-allocation owner evaluation matching `cmux_window_rules::closed::owner(&owner_facts(...))`.
#[inline]
fn entry_owner(
    machine: &Machine,
    item: &ClosedItem,
    installs: &[String],
    registry: &Registry,
    window: Option<&str>,
) -> Owner {
    if machine.local
        && let Some(recorded) =
            item.window.as_deref().and_then(|w| records::window_id_ref(w, installs))
        && let Some(&open) = registry.get(recorded)
    {
        return if Some(recorded) == window {
            Owner::Window
        } else if open {
            Owner::OtherWindow
        } else {
            Owner::None
        };
    }
    if item.kind == Kind::Window {
        return Owner::OtherWindow;
    }
    match item
        .workspace_id
        .as_deref()
        .and_then(|workspace| machine.workspace_windows.get(workspace).map(String::as_str))
    {
        None => Owner::None,
        Some(owner) if Some(owner) == window => Owner::Window,
        Some(_) => Owner::OtherWindow,
    }
}

/// Cmd-Shift-T's entry for window `window` (`newest(for:in:)`): the newest group of any level
/// that left this window, else the newest one no live window owns (a closed window among
/// them); never a group of another live window (cmux-window-rules `closed::newest`).
pub fn newest<'a>(
    machines: &'a [Machine],
    installs: &[String],
    registry: &Registry,
    window: Option<&str>,
) -> Option<Entry<'a>> {
    let mut best_window: Option<Entry<'a>> = None;
    let mut best_none: Option<Entry<'a>> = None;
    for (m, machine) in machines.iter().enumerate() {
        if !machine.serves {
            continue;
        }
        for (i, item) in machine.items.iter().enumerate() {
            if let Some(bw) = best_window
                && item.closed_at_ms <= bw.item.closed_at_ms
            {
                continue;
            }
            if best_window.is_none()
                && window.is_none()
                && let Some(bn) = best_none
                && item.closed_at_ms <= bn.item.closed_at_ms
            {
                continue;
            }
            match entry_owner(machine, item, installs, registry, window) {
                Owner::Window => {
                    if best_window.is_none_or(|b| item.closed_at_ms > b.item.closed_at_ms) {
                        best_window =
                            Some(Entry { at: EntryRef { machine: m, item: i }, machine, item });
                    }
                }
                Owner::None => {
                    if best_window.is_none()
                        && best_none.is_none_or(|b| item.closed_at_ms > b.item.closed_at_ms)
                    {
                        best_none =
                            Some(Entry { at: EntryRef { machine: m, item: i }, machine, item });
                    }
                }
                Owner::OtherWindow => {}
            }
        }
    }
    best_window.or(best_none)
}

/// Borrowed page identity matching `cmux_window_rules::closed::page_key(&item.rules_facts(machine))`.
#[inline]
pub(crate) fn page_key<'a>(item: &'a ClosedItem, machine: &'a str) -> Option<(&'a str, &'a str)> {
    if item.kind != Kind::Tab || item.group.is_some() {
        return None;
    }
    let mut tabs = item.tabs_iter();
    let tab = tabs.next()?;
    if tabs.next().is_some() {
        return None;
    }
    let url = tab.url.as_deref().unwrap_or("");
    let is_page = tab.kind == "browser"
        && !tab.empty
        && tab.page.is_none()
        && !url.is_empty()
        && url != "about:blank";
    is_page.then_some((machine, url))
}

/// `closed` (newest first, each as its item and machine) with a page closed again once, at its
/// newest close (`newestOnce`): Recently Closed and Search Tabs list a page once. Indices into
/// `closed`.
pub fn newest_once(closed: &[(&ClosedItem, &str)]) -> Vec<usize> {
    let mut seen: HashSet<(&str, &str)> = HashSet::new();
    let mut out = Vec::with_capacity(closed.len());
    for (index, &(item, machine)) in closed.iter().enumerate() {
        match page_key(item, machine) {
            None => out.push(index),
            Some(key) => {
                if seen.insert(key) {
                    out.push(index);
                }
            }
        }
    }
    out
}

/// Every close the row of `target` stands for among `closed` (`closes(of:among:)`): for a page
/// every close of it, so removing the row leaves none to take its place; else `target` alone.
/// `None` in the answer stands for `target` itself (it is not among `closed`); indices are
/// into `closed`.
pub fn closes(target: (&ClosedItem, &str), closed: &[(&ClosedItem, &str)]) -> Vec<Option<usize>> {
    let Some(page) = page_key(target.0, target.1) else {
        return vec![None];
    };
    let mut others = Vec::new();
    for (index, &(item, machine)) in closed.iter().enumerate() {
        if page_key(item, machine) == Some(page) {
            others.push(Some(index));
        }
    }
    if others.is_empty() { vec![None] } else { others }
}
