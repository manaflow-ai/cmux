//! The ops of three sidebar edits planned on the document as the app shows
//! it (the app's `SidebarDocSubgroupPlan`, `SidebarDocHostGroupPlan` and
//! `SidebarDocStore.drop`).
//!
//! - New Subgroup (remote-groups-DESIGN.md slice 3): one `group.create`
//!   inside a group, in its section. A group at the deepest level
//!   ([`MAX_GROUP_DEPTH`]) plans nothing and says why (`too_deep`), rather
//!   than an op the daemon refuses with `nesting`.
//! - A machine section as a remote group (slice 4): `section.update
//!   {host_group}` on its section, or `section.add` of that section, already
//!   a remote group, when the document has none yet. Unmarking leaves the
//!   section and its rows.
//! - A drag's drop ([`super::drop_plan`]): one `move`, or the ops that leave
//!   an archived group archived when rows are dropped on or inside it.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};
use serde_json::json;

use super::doc::Doc;
use super::model::*;

/// One plan request (`{"plan": "subgroup" | "host_group" | "drop", ...}`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "plan", rename_all = "snake_case")]
pub enum PlanRequest {
    /// A group `id` named `name` with `color` inside `parent` (a group item
    /// id, or an old personal group id). A blank `name` becomes
    /// [`DEFAULT_GROUP_NAME`]: the daemon refuses an empty one. The app sends
    /// its localized default itself.
    Subgroup {
        parent: String,
        id: ItemId,
        name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        color: Option<String>,
    },
    /// Mark (`on` true or absent) or unmark (`on` false) the remote group of
    /// daemon session `session`; `title` names a marked one's header.
    HostGroup {
        session: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        on: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        title: Option<String>,
    },
    /// A drag's drop of `items` at `to`, the target a `move` takes.
    Drop { items: Vec<ItemId>, to: Target },
}

/// The name of a new group made without one (the app's `sidebar.group.newName`
/// default).
pub const DEFAULT_GROUP_NAME: &str = "New Group";

/// Why a plan has no ops.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PlanRefusal {
    /// `parent` is not a group of the document.
    UnknownGroup,
    /// `parent` is already at the deepest level a group may have.
    TooDeep,
    /// A dropped row is pinned and the drop is into an archived group, where
    /// it would be archived or dimmed: a drag never unpins. The code is
    /// [`Refusal::Pinned`]'s, so the app shows that refusal's words.
    Pinned,
}

/// The ops of `request` on `doc`; empty when there is nothing to change.
pub fn plan(doc: &Doc, request: &PlanRequest) -> Result<Vec<Op>, PlanRefusal> {
    match request {
        PlanRequest::Subgroup { parent, id, name, color } => {
            subgroup(doc, parent, id, name, color.as_deref()).map(|op| vec![op])
        }
        PlanRequest::HostGroup { session, on, title } => {
            Ok(host_group(doc, session, on.unwrap_or(true), title.as_deref()))
        }
        PlanRequest::Drop { items, to } => super::drop_plan::drop(doc, items, to),
    }
}

/// The group item of `id`: its personal group's item ([`group_item_id`]) or
/// the item itself.
fn group<'a>(doc: &'a Doc, id: &str) -> Option<&'a Item> {
    [group_item_id(id), id.to_string()]
        .iter()
        .find_map(|candidate| doc.item(candidate).filter(|item| item.body.is_group()))
}

fn subgroup(
    doc: &Doc,
    parent: &str,
    id: &str,
    name: &str,
    color: Option<&str>,
) -> Result<Op, PlanRefusal> {
    let group = group(doc, parent).ok_or(PlanRefusal::UnknownGroup)?;
    let mut level: usize = 1;
    let mut seen = HashSet::from([group.id.as_str()]);
    let mut above = group.parent.as_deref();
    while let Some(id) = above
        && seen.insert(id)
        && let Some(item) = doc.item(id)
    {
        level = level.saturating_add(1);
        above = item.parent.as_deref();
    }
    if level >= MAX_GROUP_DEPTH {
        return Err(PlanRefusal::TooDeep);
    }
    Ok(Op::GroupCreate {
        id: Some(id.to_string()),
        name: if name.trim().is_empty() { DEFAULT_GROUP_NAME } else { name }.to_string(),
        color: color.map(str::to_string),
        icon: None,
        profile: None,
        items: Vec::new(),
        to: Some(Target {
            section: group.section.clone(),
            parent: Some(group.id.clone()),
            ..Target::default()
        }),
    })
}

fn host_group(doc: &Doc, session: &str, on: bool, title: Option<&str>) -> Vec<Op> {
    let id = machine_section_id(session);
    let title = title.filter(|title| !title.is_empty());
    let section = doc.section(&id);
    if !on {
        return match section {
            Some(section) if section.host_group => vec![Op::SectionUpdate {
                id,
                patch: SectionPatch { host_group: Some(false), ..SectionPatch::default() },
            }],
            _ => Vec::new(),
        };
    }
    if let Some(section) = section {
        let patch = SectionPatch {
            host_group: (!section.host_group).then_some(true),
            title: title.map_or(Patch::Keep, |title| Patch::Set(title.to_string())),
            ..SectionPatch::default()
        };
        if patch.host_group.is_none() && patch.title.is_keep() {
            return Vec::new();
        }
        return vec![Op::SectionUpdate { id, patch }];
    }
    // The section the daemon would make for this machine, read as the wire
    // names it, already a remote group.
    let wire = json!({
        "id": id,
        "kind": {"type": "machine", "session_id": session},
        "host_group": true,
        "title": title,
    });
    match serde_json::from_value::<Section>(wire) {
        Ok(section) => vec![Op::SectionAdd { section, place: SectionPlace::default() }],
        Err(_) => Vec::new(),
    }
}

#[cfg(test)]
#[path = "plan_tests.rs"]
mod tests;
