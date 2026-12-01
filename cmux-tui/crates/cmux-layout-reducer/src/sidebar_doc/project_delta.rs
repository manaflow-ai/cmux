//! What changed between two projections ([`project::project`]), so a pin, a
//! move or a rename hands the app the few rows it changed rather than every
//! row again (RFD 0226 piece 4: one sidebar change costs the same at 50 and
//! at 5,000 workspaces).
//!
//! The parts that grow with the workspace count go as edits: each machine's
//! nodes as one splice (the run between the common prefix and suffix), and
//! the workspace items and the archived, pinned-in-group and remote-group
//! ids keyed (set and removed). Everything else, bounded by the bands and
//! the machines rather than the workspaces, goes whole when it changed and
//! not at all when it did not. [`apply`] folds a delta onto the projection it
//! was made from; the app does the same on its own models.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::Hash;

use serde::{Deserialize, Serialize};

use super::model::*;
use super::project::{Group, Member, Node, ProjectedSection, Projection};

/// One machine's nodes: `delete` nodes at `start` give way to `insert`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeSplice {
    pub session: String,
    pub start: usize,
    pub delete: usize,
    pub insert: Vec<Node>,
}

/// Ids set and removed.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct IdChanges {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub added: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub removed: Vec<String>,
}

impl IdChanges {
    pub fn is_empty(&self) -> bool {
        self.added.is_empty() && self.removed.is_empty()
    }
}

/// The changes from one projection to the next. An absent field did not change.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Delta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sections: Option<Vec<ProjectedSection>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub machines: Vec<NodeSplice>,
    /// Sessions that no longer list (their nodes are gone).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub machines_removed: Vec<String>,
    /// Workspaces whose placing item is new or changed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub items_set: Vec<Member>,
    /// Workspaces no item places any more.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub items_removed: Vec<WorkspaceRef>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_sections: Option<BTreeMap<String, SectionId>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine_order: Option<Vec<SectionId>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unplaced: Option<Vec<WorkspaceRef>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub band_groups: Option<Vec<Group>>,
    #[serde(default, skip_serializing_if = "IdChanges::is_empty")]
    pub host_groups: IdChanges,
    #[serde(default, skip_serializing_if = "IdChanges::is_empty")]
    pub archived: IdChanges,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_sorts: Option<BTreeMap<ItemId, String>>,
    #[serde(default, skip_serializing_if = "IdChanges::is_empty")]
    pub pinned_in_group: IdChanges,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_row_limits: Option<BTreeMap<ItemId, u32>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_revealed: Option<BTreeMap<ItemId, u32>>,
}

impl Delta {
    pub fn is_empty(&self) -> bool {
        *self == Delta::default()
    }
}

fn whole<T: PartialEq + Clone>(old: &T, new: &T) -> Option<T> {
    (old != new).then(|| new.clone())
}

/// The run of `new` between the prefix and suffix it shares with `old`.
fn splice<T: PartialEq + Clone>(old: &[T], new: &[T]) -> Option<(usize, usize, Vec<T>)> {
    let prefix = old.iter().zip(new).take_while(|(a, b)| a == b).count();
    let (old_rest, new_rest) = (old.get(prefix..)?, new.get(prefix..)?);
    let suffix =
        old_rest.iter().rev().zip(new_rest.iter().rev()).take_while(|(a, b)| a == b).count();
    let delete = old_rest.len() - suffix;
    let insert = new_rest.get(..new_rest.len() - suffix)?;
    (delete > 0 || !insert.is_empty()).then(|| (prefix, delete, insert.to_vec()))
}

fn ids(old: &[String], new: &[String]) -> IdChanges {
    let (before, after): (HashSet<&String>, HashSet<&String>) =
        (old.iter().collect(), new.iter().collect());
    let mut added: Vec<String> = after.difference(&before).map(|id| (*id).clone()).collect();
    let mut removed: Vec<String> = before.difference(&after).map(|id| (*id).clone()).collect();
    added.sort();
    removed.sort();
    IdChanges { added, removed }
}

/// Each workspace's placing item; a later member wins, as the app's table reads them.
fn placements(members: &[Member]) -> HashMap<(&str, &str), &Member> {
    members
        .iter()
        .map(|member| {
            let key =
                (member.reference.session_id.as_str(), member.reference.workspace_id.as_str());
            (key, member)
        })
        .collect()
}

/// The changes that turn `old` into `new`.
pub fn diff(old: &Projection, new: &Projection) -> Delta {
    let mut machines = Vec::new();
    for (session, nodes) in &new.machines {
        let before = old.machines.get(session).map_or(&[][..], Vec::as_slice);
        if !old.machines.contains_key(session) && nodes.is_empty() {
            machines.push(NodeSplice {
                session: session.clone(),
                start: 0,
                delete: 0,
                insert: Vec::new(),
            });
        } else if let Some((start, delete, insert)) = splice(before, nodes) {
            machines.push(NodeSplice { session: session.clone(), start, delete, insert });
        }
    }
    let machines_removed = old
        .machines
        .keys()
        .filter(|session| !new.machines.contains_key(*session))
        .cloned()
        .collect();
    let (before, after) = (placements(&old.items), placements(&new.items));
    let mut items_set: Vec<Member> = after
        .iter()
        .filter(|(key, member)| before.get(*key) != Some(*member))
        .map(|(_, member)| (*member).clone())
        .collect();
    items_set.sort_by(|a, b| a.item.cmp(&b.item));
    let mut items_removed: Vec<WorkspaceRef> = before
        .iter()
        .filter(|(key, _)| !after.contains_key(*key))
        .map(|(_, member)| member.reference.clone())
        .collect();
    items_removed
        .sort_by(|a, b| (&a.session_id, &a.workspace_id).cmp(&(&b.session_id, &b.workspace_id)));
    Delta {
        sections: whole(&old.sections, &new.sections),
        machines,
        machines_removed,
        items_set,
        items_removed,
        machine_sections: whole(&old.machine_sections, &new.machine_sections),
        machine_order: whole(&old.machine_order, &new.machine_order),
        unplaced: whole(&old.unplaced, &new.unplaced),
        band_groups: whole(&old.band_groups, &new.band_groups),
        host_groups: ids(&old.host_groups, &new.host_groups),
        archived: ids(&old.archived, &new.archived),
        group_sorts: whole(&old.group_sorts, &new.group_sorts),
        pinned_in_group: ids(&old.pinned_in_group, &new.pinned_in_group),
        group_row_limits: whole(&old.group_row_limits, &new.group_row_limits),
        group_revealed: whole(&old.group_revealed, &new.group_revealed),
    }
}

fn apply_ids(list: &mut Vec<String>, changes: &IdChanges) {
    let removed: HashSet<&String> = changes.removed.iter().collect();
    list.retain(|id| !removed.contains(id));
    let present: HashSet<String> = list.iter().cloned().collect();
    list.extend(changes.added.iter().filter(|id| !present.contains(*id)).cloned());
}

fn set_if<T: Clone>(field: &mut T, value: &Option<T>) {
    if let Some(value) = value {
        field.clone_from(value);
    }
}

/// Folds `delta` onto the projection it was made from. Keyed parts (the items
/// and the id lists) keep their content, not their order: the app reads them as
/// a table and as sets. False when a splice does not fit (another base).
pub fn apply(projection: &mut Projection, delta: &Delta) -> bool {
    for session in &delta.machines_removed {
        projection.machines.remove(session);
    }
    for edit in &delta.machines {
        let nodes = projection.machines.entry(edit.session.clone()).or_default();
        let Some(end) = edit.start.checked_add(edit.delete).filter(|end| *end <= nodes.len())
        else {
            return false;
        };
        nodes.splice(edit.start..end, edit.insert.iter().cloned());
    }
    let removed: HashSet<(&str, &str)> = delta
        .items_removed
        .iter()
        .map(|r| (r.session_id.as_str(), r.workspace_id.as_str()))
        .collect();
    let set: HashSet<(&str, &str)> = delta
        .items_set
        .iter()
        .map(|m| (m.reference.session_id.as_str(), m.reference.workspace_id.as_str()))
        .collect();
    projection.items.retain(|member| {
        let key = (member.reference.session_id.as_str(), member.reference.workspace_id.as_str());
        !removed.contains(&key) && !set.contains(&key)
    });
    projection.items.extend(delta.items_set.iter().cloned());
    set_if(&mut projection.sections, &delta.sections);
    set_if(&mut projection.machine_sections, &delta.machine_sections);
    set_if(&mut projection.machine_order, &delta.machine_order);
    set_if(&mut projection.unplaced, &delta.unplaced);
    set_if(&mut projection.band_groups, &delta.band_groups);
    apply_ids(&mut projection.host_groups, &delta.host_groups);
    apply_ids(&mut projection.archived, &delta.archived);
    set_if(&mut projection.group_sorts, &delta.group_sorts);
    apply_ids(&mut projection.pinned_in_group, &delta.pinned_in_group);
    set_if(&mut projection.group_row_limits, &delta.group_row_limits);
    set_if(&mut projection.group_revealed, &delta.group_revealed);
    true
}

/// `projection` with its keyed parts in one order, so two projections the app
/// reads alike compare equal.
pub fn normalized(projection: &Projection) -> Projection {
    fn sorted<T: Ord + Clone + Eq + Hash>(list: &[T]) -> Vec<T> {
        let mut list: Vec<T> = list.iter().cloned().collect::<HashSet<T>>().into_iter().collect();
        list.sort();
        list
    }
    let mut out = projection.clone();
    let mut items: Vec<Member> = placements(&projection.items).into_values().cloned().collect();
    items.sort_by(|a, b| a.item.cmp(&b.item));
    out.items = items;
    out.host_groups = sorted(&projection.host_groups);
    out.archived = sorted(&projection.archived);
    out.pinned_in_group = sorted(&projection.pinned_in_group);
    out
}
