//! Archiving (plans/cmux-next/archiving-DESIGN.md). An archived item stays
//! in its own sibling list (its group, or its section's top level), lists
//! after the unarchived siblings and draws dimmed, with its subtree. Every
//! move keeps the two runs apart ([`archived_side`]), so a new or dropped
//! item never lands below an archived one. Unarchive puts the item back after
//! the sibling it followed when it was archived, while that sibling is still
//! there and not archived; else last among the unarchived siblings.
//!
//! Groups follow their members (auto-archive-DESIGN.md "Groups"): when an
//! archive leaves a group with members and none of them unarchived, the
//! group archives too (`extra.archived_by = "members"`), and so on up the
//! tree. Unarchiving an item, or moving a live item into an archived group,
//! unarchives its archived groups first, so a restored row never draws
//! dimmed under a dimmed header.

use std::collections::HashSet;

use serde_json::Value;

use super::doc::{Doc, ListEntry};
use super::model::*;
use super::reduce::{Tx, neighbors, place};

/// Archive `ids`: mark each, remember the sibling before it, and move it to
/// the end of its own list. An item pinned in its group is unpinned there.
/// Every sibling before is read before anything moves, so items archived
/// together come back in their order.
pub(super) fn archive(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    archive_marked(tx, ids)?;
    roll_up(tx, ids)
}

/// Archive `ids` themselves, without the roll-up of their groups.
fn archive_marked(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    let mut befores = Vec::with_capacity(ids.len());
    for id in in_list_order(tx.doc, ids)? {
        let item = tx.doc.item(&id).ok_or(Refusal::UnknownItem)?;
        if item.archived() {
            continue;
        }
        let after = tx
            .doc
            .list_entries(&item.section, item.parent.as_deref())
            .and_then(|set| {
                Doc::entry_before(set, &(item.order.clone(), item.id.clone()), &|_| false)
            })
            .map_or(Value::Null, |(_, id)| Value::String(id.clone()));
        befores.push((id, after));
    }
    for (id, after) in befores {
        let id = &id;
        let item = tx.doc.item(id).ok_or(Refusal::UnknownItem)?;
        let (section, parent) = (item.section.clone(), item.parent.clone());
        tx.edit_item(id, |item| {
            item.extra.remove(PINNED_IN_GROUP_KEY);
            item.extra.insert(ARCHIVED_KEY.into(), Value::Bool(true));
            item.extra.insert(UNARCHIVE_TO_KEY.into(), serde_json::json!({ "after": after }));
            Ok(())
        })?;
        let to = Target { section, parent, ..Target::default() };
        place(tx, std::slice::from_ref(id), &to)?;
    }
    Ok(())
}

/// The groups that hold `ids` and now have members, none of them unarchived,
/// archive too (marked `archived_by: "members"`), nearest first, so a nested
/// group that empties out empties its parent the same way.
fn roll_up(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    let mut parents: Vec<ItemId> =
        ids.iter().filter_map(|id| tx.doc.item(id)?.parent.clone()).collect();
    // A group is looked at again when one of its child groups archives: an
    // outer group checked before its inner one emptied must not be skipped.
    while let Some(group_id) = parents.pop() {
        let Some(group) = tx.doc.item(&group_id) else { continue };
        if !group.body.is_group() || group.archived() {
            continue;
        }
        let above = group.parent.clone();
        let emptied = {
            let mut members = tx.doc.list(&group.section, Some(group.id.as_str())).peekable();
            members.peek().is_some() && members.all(Item::archived)
        };
        if !emptied {
            continue;
        }
        archive_marked(tx, std::slice::from_ref(&group_id))?;
        tx.edit_item(&group_id, |item| {
            item.extra.insert(ARCHIVED_BY_KEY.into(), Value::String(ARCHIVED_BY_MEMBERS.into()));
            Ok(())
        })?;
        if let Some(above) = above {
            parents.push(above);
        }
    }
    Ok(())
}

/// The archived groups that hold `ids`, outermost first: Unarchive and a
/// live drop into one restore them, so the item does not draw dimmed.
pub(super) fn archived_ancestors(doc: &Doc, ids: &[ItemId]) -> Vec<ItemId> {
    let mut out: Vec<(usize, ItemId)> = Vec::new();
    for id in ids {
        let Some(item) = doc.item(id) else { continue };
        for (depth, group) in doc.ancestors(item).into_iter().rev().enumerate() {
            if group.archived() && !out.iter().any(|(_, seen)| *seen == group.id) {
                out.push((depth, group.id.clone()));
            }
        }
    }
    out.sort_by_key(|(depth, _)| *depth);
    out.into_iter().map(|(_, id)| id).collect()
}

/// Unarchive the archived groups above the live items of `ids` (after a move
/// or an adopt put them there).
pub(super) fn wake_groups_of(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    let live: Vec<ItemId> = ids
        .iter()
        .filter(|id| tx.doc.item(id).is_some_and(|item| !item.archived()))
        .cloned()
        .collect();
    let groups = archived_ancestors(tx.doc, &live);
    if groups.is_empty() {
        return Ok(());
    }
    unarchive_marked(tx, &groups)
}

/// A move of `ids` to `to`. It unarchives the archived groups the live ones
/// ENTERED with it: the ones above an item after the move that were not above
/// it before. A row moved inside an archived group it was in already (a
/// notification's move to the top, a reorder) entered nothing, so that group
/// stays archived and keeps its place.
pub(super) fn place_moved(tx: &mut Tx, ids: &[ItemId], to: &Target) -> Result<(), Refusal> {
    let before = groups_above(tx.doc, ids);
    place(tx, ids, to)?;
    wake_entered_groups(tx, ids, &before)
}

/// The groups above an item, by item ([`groups_above`]).
type GroupsAbove = std::collections::HashMap<ItemId, HashSet<ItemId>>;

/// The groups above each of `ids`.
fn groups_above(doc: &Doc, ids: &[ItemId]) -> GroupsAbove {
    ids.iter()
        .filter_map(|id| {
            let above = doc.ancestors(doc.item(id)?).into_iter().map(|group| group.id.clone());
            Some((id.clone(), above.collect()))
        })
        .collect()
}

/// Unarchive the archived groups above the live items of `ids` now that were
/// not above them `before`, outermost first.
fn wake_entered_groups(tx: &mut Tx, ids: &[ItemId], before: &GroupsAbove) -> Result<(), Refusal> {
    let mut entered: Vec<(usize, ItemId)> = Vec::new();
    for id in ids {
        let Some(item) = tx.doc.item(id).filter(|item| !item.archived()) else { continue };
        let was_above = before.get(id);
        for (depth, group) in tx.doc.ancestors(item).into_iter().rev().enumerate() {
            if group.archived()
                && !was_above.is_some_and(|above| above.contains(&group.id))
                && !entered.iter().any(|(_, seen)| *seen == group.id)
            {
                entered.push((depth, group.id.clone()));
            }
        }
    }
    if entered.is_empty() {
        return Ok(());
    }
    entered.sort_by_key(|(depth, _)| *depth);
    let groups: Vec<ItemId> = entered.into_iter().map(|(_, id)| id).collect();
    unarchive_marked(tx, &groups)
}

/// Unarchive `ids`: clear the mark and put each back where it was archived
/// from (see the module docs). Items that are not archived are skipped.
/// In list order, so each one's remembered sibling is back before it is.
/// The archived groups above them come back first (outermost first).
pub(super) fn unarchive(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    let groups = archived_ancestors(tx.doc, ids);
    if !groups.is_empty() {
        unarchive_marked(tx, &groups)?;
    }
    unarchive_marked(tx, ids)
}

/// Unarchive `ids` themselves, in list order.
fn unarchive_marked(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    for id in &in_list_order(tx.doc, ids)? {
        let item = tx.doc.item(id).ok_or(Refusal::UnknownItem)?;
        if !item.archived() {
            continue;
        }
        let (section, parent) = (item.section.clone(), item.parent.clone());
        let remembered = item.extra.get(UNARCHIVE_TO_KEY).map(|place| place.get("after").cloned());
        let to = match remembered {
            // It was first in its list.
            Some(Some(Value::Null)) => {
                Target { section, parent, index: Some(0), ..Target::default() }
            }
            Some(Some(Value::String(after)))
                if tx.doc.item(&after).is_some_and(|anchor| {
                    anchor.id != *id
                        && anchor.section == section
                        && anchor.parent == parent
                        && !anchor.archived()
                }) =>
            {
                Target { section, parent, after: Some(after), ..Target::default() }
            }
            // Nowhere (still) remembered: last among the unarchived siblings.
            _ => Target { section, parent, ..Target::default() },
        };
        tx.edit_item(id, |item| {
            item.extra.remove(ARCHIVED_KEY);
            item.extra.remove(UNARCHIVE_TO_KEY);
            item.extra.remove(ARCHIVED_BY_KEY);
            Ok(())
        })?;
        place(tx, std::slice::from_ref(id), &to)?;
    }
    Ok(())
}

/// `ids` without repeats, in the order the sidebar lists them within each
/// sibling list (the order keys); lists keep the order they first appear in.
fn in_list_order(doc: &Doc, ids: &[ItemId]) -> Result<Vec<ItemId>, Refusal> {
    type List = ((SectionId, Option<ItemId>), Vec<ListEntry>);
    let mut lists: Vec<List> = Vec::new();
    for id in ids {
        let item = doc.item(id).ok_or(Refusal::UnknownItem)?;
        let list = (item.section.clone(), item.parent.clone());
        let entry = (item.order.clone(), item.id.clone());
        match lists.iter_mut().find(|(key, _)| *key == list) {
            Some((_, entries)) if !entries.contains(&entry) => entries.push(entry),
            Some(_) => {}
            None => lists.push((list, vec![entry])),
        }
    }
    Ok(lists
        .into_iter()
        .flat_map(|(_, mut entries)| {
            entries.sort();
            entries.into_iter().map(|(_, id)| id)
        })
        .collect())
}

/// `to` moved to the archived (or unarchived) side of its sibling list: the
/// archived run is the list's tail.
pub(super) fn archived_side(
    doc: &Doc,
    to: &Target,
    moved: &HashSet<ItemId>,
    archived: bool,
) -> Result<Target, Refusal> {
    let siblings: Vec<&ListEntry> = doc
        .list_entries(&to.section, to.parent.as_deref())
        .map(|set| set.iter().filter(|(_, id)| !moved.contains(id)).collect())
        .unwrap_or_default();
    let tail = siblings.iter().filter(|(_, id)| doc.item(id).is_some_and(Item::archived)).count();
    let start = siblings.len() - tail;
    let (_, high) = neighbors(doc, to, moved)?;
    let at = high
        .as_ref()
        .and_then(|high| siblings.iter().position(|entry| *entry == high))
        .unwrap_or(siblings.len());
    let clamped = if archived { at.max(start) } else { at.min(start) };
    if clamped == at {
        return Ok(to.clone());
    }
    Ok(Target {
        section: to.section.clone(),
        parent: to.parent.clone(),
        index: Some(i64::try_from(clamped).unwrap_or(i64::MAX)),
        ..Target::default()
    })
}
