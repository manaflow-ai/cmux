//! The ops of a drag's drop (the app's `SidebarDocStore.drop`).
//!
//! A drop is one `move`, except on or inside an archived group. A plain move of a live row there
//! unarchives the group, so that a restored row never draws dimmed under a dimmed header
//! ([`super::archive`]). That is right for Move to Group in a menu or from the CLI, which bring the
//! group back with the row, and wrong for a drag (the user, 2026-12-08: "i should be able to move
//! archived and unarchived workspaces alike into an archived group"). A row dropped there joins the
//! group, the group stays archived, and the group's own Unarchive brings the row back with the
//! rest.
//!
//! It is planned with the ops every daemon and every client's mirror already reads, sent as one
//! change:
//!
//! - A group archived by hand holds its rows as they are and dims them. The plan is the move, which
//!   unarchives the group and every archived group above it, then an `archive` of those groups
//!   again. The row takes no mark of its own.
//! - A group that archived with its members ([`ARCHIVED_BY_MEMBERS`]) holds archived rows only. The
//!   live rows take the mark first (`archive`), then every row moves, so each rests at the gap it
//!   was dropped at.
//! - A row that is archived already joins either kind as it is: the one `move`.
//!
//! No other group changes. The plan runs on a copy of the document, and a group it archived or
//! unarchived on the way (a source group whose last live row left, a group above the one that was
//! archived again) is put back by one more op, until the copy's archived rows are the ones meant. A
//! group the move woke goes back to its place among its archived siblings.
//!
//! A drag never pins or unpins, and archiving a row unpins it, so a pinned row is refused
//! ([`PlanRefusal::Pinned`]).

use std::collections::HashSet;

use serde_json::Value;

use super::doc::Doc;
use super::model::*;
use super::plan::PlanRefusal;
use super::reduce::apply_in_place;

/// The most ops a plan adds to put other groups back. A plan that is still not right after them is
/// dropped for the plain move.
const REPAIRS: usize = 8;

/// The ops of a drop of `items` at `to` on `doc`.
pub(super) fn drop(doc: &Doc, items: &[ItemId], to: &Target) -> Result<Vec<Op>, PlanRefusal> {
    let plain = Op::Move { items: items.to_vec(), to: to.clone() };
    let Some(group) = to.parent.as_deref().and_then(|id| doc.item(id)) else {
        return Ok(vec![plain]);
    };
    if !group.archived() && !doc.ancestors(group).iter().any(|above| above.archived()) {
        return Ok(vec![plain]);
    }
    let dragged: Vec<&Item> = items.iter().filter_map(|id| doc.item(id)).collect();
    if dragged.iter().any(|item| pinned(doc, item)) {
        return Err(PlanRefusal::Pinned);
    }
    let live: Vec<ItemId> =
        dragged.iter().filter(|item| !item.archived()).map(|item| item.id.clone()).collect();
    if live.is_empty() {
        return Ok(vec![plain]);
    }
    let mut want = archived(doc);
    let mut ops = Vec::new();
    if group.archived() && archived_by_members(group) {
        want.extend(live.iter().cloned());
        ops.push(Op::Archive { items: live });
    }
    ops.push(plain.clone());
    let mut copy = doc.clone();
    let mut mint = ItemId::new;
    // A move the reducer refuses is left to say why itself.
    if apply_in_place(&mut copy, &ops, &mut mint).is_err() {
        return Ok(vec![plain]);
    }
    let mut again: Vec<ItemId> = Vec::new();
    for _ in 0..REPAIRS {
        let have = archived(&copy);
        let rolled = sorted(have.difference(&want));
        let woken = sorted(want.difference(&have));
        let repair = if !rolled.is_empty() {
            Op::Unarchive { items: rolled }
        } else if !woken.is_empty() {
            again.extend(woken.iter().cloned());
            Op::Archive { items: woken }
        } else {
            ops.extend(back_in_place(doc, &mut copy, &again, items));
            return Ok(ops);
        };
        if apply_in_place(&mut copy, std::slice::from_ref(&repair), &mut mint).is_err() {
            break;
        }
        ops.push(repair);
    }
    Ok(vec![plain])
}

/// Whether `item` is a pinned row: a member pinned in its group, or a workspace or group at the top
/// level of a section of the top region.
fn pinned(doc: &Doc, item: &Item) -> bool {
    item.pinned_in_group()
        || (item.parent.is_none()
            && (item.body.is_group() || item.body.workspace().is_some())
            && doc
                .section(&item.section)
                .is_some_and(|section| matches!(section.region, Region::Top)))
}

fn archived_by_members(group: &Item) -> bool {
    group.extra.get(ARCHIVED_BY_KEY).and_then(Value::as_str) == Some(ARCHIVED_BY_MEMBERS)
}

/// The ids of every archived row of `doc`.
fn archived(doc: &Doc) -> HashSet<ItemId> {
    doc.items_unordered().filter(|item| item.archived()).map(|item| item.id.clone()).collect()
}

fn sorted<'a>(ids: impl Iterator<Item = &'a ItemId>) -> Vec<ItemId> {
    let mut ids: Vec<ItemId> = ids.cloned().collect();
    ids.sort();
    ids
}

/// The sibling listed right after `id`, the dragged rows left out.
fn next_sibling<'a>(doc: &'a Doc, id: &str, dragged: &[ItemId]) -> Option<&'a Item> {
    let item = doc.item(id)?;
    doc.list(&item.section, item.parent.as_deref())
        .filter(|sibling| !dragged.contains(&sibling.id))
        .skip_while(|sibling| sibling.id != id)
        .nth(1)
}

/// The moves that put each group of `again` back before the sibling that followed it in `doc`:
/// archiving it again listed it last among its archived siblings. Applied to `copy` as they are
/// planned; a move the reducer refuses is left out.
fn back_in_place(doc: &Doc, copy: &mut Doc, again: &[ItemId], dragged: &[ItemId]) -> Vec<Op> {
    let mut moves = Vec::new();
    let mut mint = ItemId::new;
    for id in again {
        let Some(next) = next_sibling(doc, id, dragged) else { continue };
        if next_sibling(copy, id, dragged).is_some_and(|now| now.id == next.id) {
            continue;
        }
        let Some(group) = copy.item(id) else { continue };
        if copy
            .item(&next.id)
            .is_none_or(|now| (&now.section, &now.parent) != (&group.section, &group.parent))
        {
            continue;
        }
        let to = Target {
            section: group.section.clone(),
            parent: group.parent.clone(),
            before: Some(next.id.clone()),
            ..Target::default()
        };
        let back = Op::Move { items: vec![id.clone()], to };
        if apply_in_place(copy, std::slice::from_ref(&back), &mut mint).is_ok() {
            moves.push(back);
        }
    }
    moves
}

#[cfg(test)]
#[path = "drop_plan_tests.rs"]
mod tests;
