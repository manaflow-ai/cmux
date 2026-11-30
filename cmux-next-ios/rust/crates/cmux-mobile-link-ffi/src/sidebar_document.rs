//! The linked Mac's sidebar as its sidebar document draws it (`sidebar-doc-v1`,
//! issue https://github.com/manaflow-ai/cmux/issues/68902).
//!
//! A Mac on the document draws Pinned, the order of its workspaces and its
//! groups from `sidebar.get`, through the reducer's `view` (cmux-layout-reducer
//! `sidebar_doc::view`, the rows the Mac's `SidebarMirror` hands its list). The
//! phone used to rebuild that list from older stores the daemon writes back to
//! (`list-personal` rows and groups, `sidebar_layout`), and those copies drift:
//! a group's slot (`top_index`) is not written back when it moves, a member
//! moved inside a group keeps its old personal index, and a legacy pin flag
//! the Mac's unpin no longer clears stays set. So the phone now runs the same
//! `view` over the same document, and reads the answer here:
//!
//! - Pinned: the workspace rows of `sec_pinned`, at any depth, in drawn order.
//! - Each machine's workspace list: the workspace rows of its section in
//!   drawn order, each with the top-level group it sits under (a nested
//!   group's members belong to their top group, so the phone's group stays
//!   one run, as the Mac draws it).
//! - The groups of each machine section, top level, in drawn order.
//!
//! Every workspace the document places counts as live here: the phone only
//! maps rows of workspaces in its own tree, and a live workspace the
//! document does not place yet goes where `view` puts it (`apply_document`).

use std::collections::{HashMap, HashSet};

use cmux_layout_reducer::sidebar_doc::view::{LiveWorkspace, ViewRequest, view};
use cmux_layout_reducer::sidebar_doc::{Body, Doc, MACHINE_SECTION_PREFIX, PINNED_SECTION_ID};
use serde_json::Value;

use crate::workspace_arrangement::ArrangementPin;
use crate::workspace_groups::PhoneWorkspaceGroup;

/// One workspace row of this Mac's machine section, in drawn order.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DocumentRow {
    /// The workspace's public id (`ws_…`).
    pub resource_id: String,
    /// The id of the top-level group it sits under (the old personal group
    /// id: the document's `itm_g_` prefix taken off), if any.
    pub group: Option<String>,
    /// It draws archived (archived, or under an archived group); a live
    /// workspace the document does not place yet goes above the archived tail.
    pub archived: bool,
}

/// One machine section's list: its workspace rows and top-level groups.
#[derive(Debug, Clone, PartialEq, Eq, Default, uniffi::Record)]
pub struct DocumentMachine {
    /// Its workspace rows, in drawn order.
    pub rows: Vec<DocumentRow>,
    /// Its top-level groups, in drawn order (`index` is the place).
    pub groups: Vec<PhoneWorkspaceGroup>,
}

/// What the Mac's sidebar document draws, for the phone.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SidebarDocument {
    /// The document's revision.
    pub revision: String,
    /// Pinned workspace items in drawn order (any machine's).
    pub pins: Vec<ArrangementPin>,
    /// The item id of every workspace item, by ref value (`<session>:<ws_…>`).
    pub items: HashMap<String, String>,
    /// Each machine section's list, by session id (the phone takes the one
    /// of the Mac's `registry_id`).
    pub machines: HashMap<String, DocumentMachine>,
}

/// The old personal group id of a document group item (`itm_g_<id>` is an
/// old group migrated into the document; a group made on the document keeps
/// one id in both). The daemon's `legacy_group_id`, so the phone's group
/// verbs (`workspace.place`, `workspace_group.*`) name the group it knows.
pub fn legacy_group_id(item: &str) -> String {
    item.strip_prefix("itm_g_").unwrap_or(item).to_string()
}

fn ref_value(session: &str, workspace: &str) -> String {
    format!("{session}:{workspace}")
}

/// Parses a `sidebar.get` reply (the whole `cmux.protocol/2` line, or its
/// `result`) and lists what the Mac draws. None when the reply is not a
/// document (an older Mac, or a refusal).
#[uniffi::export]
pub fn sidebar_document(reply: String) -> Option<SidebarDocument> {
    let value: Value = serde_json::from_str(&reply).ok()?;
    if value.get("ok").and_then(Value::as_bool) == Some(false) {
        return None;
    }
    let result = value.get("result").cloned().unwrap_or(value);
    if result.get("revision").is_none() || !result.get("items").is_some_and(Value::is_array) {
        return None;
    }
    let doc: Doc = serde_json::from_value(result).ok()?;
    Some(read(&doc))
}

/// [`sidebar_document`] on a parsed document.
pub fn read(doc: &Doc) -> SidebarDocument {
    let mut items = HashMap::new();
    let mut live = Vec::new();
    let mut seen = HashSet::new();
    for item in doc.items_in_order() {
        let Some(reference) = item.body.workspace() else { continue };
        items.insert(ref_value(&reference.session_id, &reference.workspace_id), item.id.clone());
        if seen.insert((reference.session_id.clone(), reference.workspace_id.clone())) {
            live.push(LiveWorkspace {
                session_id: reference.session_id.clone(),
                workspace_id: reference.workspace_id.clone(),
                title: None,
            });
        }
    }
    // Every group and section open: the phone folds groups itself (the
    // group's own `collapsed` comes with it).
    let request = ViewRequest { live, collapsed: Some(Vec::new()), ..ViewRequest::default() };
    let mut pins = Vec::new();
    let mut machines: HashMap<String, DocumentMachine> = HashMap::new();
    // The top-level group the rows below sit under, while depth > 0.
    let mut top_group: Option<String> = None;
    for row in view(doc, &request) {
        if row.section == PINNED_SECTION_ID {
            if let Some(reference) = &row.reference {
                pins.push(ArrangementPin {
                    item_id: row.item.clone().unwrap_or_else(|| row.key.clone()),
                    value: ref_value(&reference.session_id, &reference.workspace_id),
                });
            }
            continue;
        }
        let Some(session) = row.section.strip_prefix(MACHINE_SECTION_PREFIX) else { continue };
        if row.kind == "section" {
            continue;
        }
        let machine = machines.entry(session.to_string()).or_default();
        if row.depth == 0 {
            top_group = None;
        }
        if row.kind == "group" {
            if row.depth == 0 {
                let item = row.item.as_deref().and_then(|id| doc.item(id));
                if let Some(Body::Group { name, color, collapsed, profile, .. }) = item.map(|i| &i.body) {
                    let id = legacy_group_id(&row.key);
                    top_group = Some(id.clone());
                    machine.groups.push(PhoneWorkspaceGroup {
                        id,
                        name: name.clone(),
                        color: color.clone(),
                        is_collapsed: *collapsed,
                        index: machine.groups.len() as i64,
                        top_index: None,
                        room: profile.clone(),
                        is_pinned: Some(false),
                    });
                }
            }
            continue;
        }
        let Some(reference) = &row.reference else { continue };
        machine.rows.push(DocumentRow {
            resource_id: reference.workspace_id.clone(),
            group: if row.depth > 0 { top_group.clone() } else { None },
            archived: row.archived,
        });
    }
    SidebarDocument { revision: doc.revision.to_string(), pins, items, machines }
}

/// Each workspace's place in the Mac's drawn order and its group, as indices
/// of `resource_ids` (the phone's workspaces, in the daemon's order; none:
/// a workspace with no public id). A workspace the document does not place
/// goes above the archived tail, in daemon order, as `view` lists it.
pub fn apply_document(rows: &[DocumentRow], resource_ids: &[Option<&str>]) -> Vec<(i64, Option<String>)> {
    let mut at: HashMap<&str, usize> = HashMap::with_capacity(rows.len());
    for (index, row) in rows.iter().enumerate() {
        at.entry(row.resource_id.as_str()).or_insert(index);
    }
    // The archived tail: the trailing top-level rows that draw archived.
    let mut tail = rows.len();
    for (index, row) in rows.iter().enumerate().rev() {
        if row.group.is_some() {
            continue;
        }
        if !row.archived {
            break;
        }
        tail = index;
    }
    let mut order: Vec<Option<usize>> = Vec::with_capacity(rows.len() + resource_ids.len());
    order.extend((0..tail).map(Some));
    let mut unplaced = Vec::new();
    for (i, resource) in resource_ids.iter().enumerate() {
        if resource.is_none_or(|id| !at.contains_key(id)) {
            unplaced.push(i);
        }
    }
    order.extend(std::iter::repeat_n(None, unplaced.len()));
    order.extend((tail..rows.len()).map(Some));
    // Row index -> drawn place; the unplaced take the gap above the tail.
    let mut place_of_row = vec![0i64; rows.len()];
    let mut next_unplaced = Vec::with_capacity(unplaced.len());
    for (place, entry) in order.iter().enumerate() {
        match entry {
            Some(row) => place_of_row[*row] = place as i64,
            None => next_unplaced.push(place as i64),
        }
    }
    let mut unplaced_place: HashMap<usize, i64> = HashMap::with_capacity(unplaced.len());
    for (i, place) in unplaced.iter().zip(next_unplaced) {
        unplaced_place.insert(*i, place);
    }
    resource_ids
        .iter()
        .enumerate()
        .map(|(i, resource)| match resource.and_then(|id| at.get(id)) {
            Some(&row) => (place_of_row[row], rows[row].group.clone()),
            None => (unplaced_place.get(&i).copied().unwrap_or(i64::MAX), None),
        })
        .collect()
}

#[cfg(test)]
#[path = "sidebar_document_tests.rs"]
mod tests;
