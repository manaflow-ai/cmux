//! Unpin rules for the sidebar document (`Op::Unpin`).

use std::collections::{HashMap, HashSet};

use serde_json::Value;

use super::doc::Doc;
use super::model::{
    Item, ItemId, PINNED_IN_GROUP_KEY, PINNED_SECTION_ID, Refusal, Section, Target, UNPIN_TO_KEY,
};
use super::reduce::{Tx, ensure_machine_section, place, validate_placement};

/// Return a selected parent or anchor before any row that remembers it. Rows
/// that remember the same insertion point must return last sibling first:
/// each insertion immediately after the shared anchor precedes the last one.
fn unpin_order(doc: &Doc, ids: &[ItemId]) -> Result<Vec<ItemId>, Refusal> {
    let selected: HashSet<_> = ids.iter().map(String::as_str).collect();
    let mut stack = Vec::with_capacity(ids.len());
    let mut sibling_runs: HashMap<_, Vec<_>> = HashMap::new();
    for id in ids.iter().rev() {
        let item = doc.item(id).ok_or(Refusal::UnknownItem)?;
        stack.push((item, false));
        if let Some(place) = item.extra.get(UNPIN_TO_KEY) {
            let key = |field: &str| place.get(field).and_then(Value::as_str);
            if let Some(section) = key("section") {
                // Old places have no source order. Their order in Pinned is
                // the only surviving order for siblings with the same place.
                let order = key("order").unwrap_or(&item.order);
                let parent = key("parent");
                // A saved parent is followed across sections, so two rows
                // pinned before and after their group moved share one run.
                let run = sibling_runs
                    .entry((parent.is_none().then_some(section), parent, key("after")))
                    .or_default();
                run.push((order, item));
            }
        }
    }
    let mut later_sibling = HashMap::new();
    for run in sibling_runs.values_mut() {
        run.sort_unstable_by_key(|(order, item)| (*order, item.id.as_str()));
        for ((_, earlier), (_, later)) in run.iter().zip(run.iter().skip(1)) {
            later_sibling.insert(earlier.id.as_str(), *later);
        }
    }

    let mut seen = HashSet::new();
    let mut ordered = Vec::with_capacity(ids.len());
    while let Some((item, ready)) = stack.pop() {
        if ready {
            ordered.push(item.id.clone());
        } else if seen.insert(item.id.as_str()) {
            stack.push((item, true));
            if let Some(next) = later_sibling.get(item.id.as_str()) {
                stack.push((next, false));
            }
            if let Some(place) = item.extra.get(UNPIN_TO_KEY) {
                for field in ["after", "parent"] {
                    if let Some(anchor) =
                        place.get(field).and_then(Value::as_str).and_then(|id| doc.item(id))
                    {
                        // A member of a selected pinned tree comes back with its root.
                        let root = doc.root(anchor);
                        if selected.contains(root.id.as_str()) {
                            stack.push((root, false));
                        }
                    }
                }
            }
        }
    }
    Ok(ordered)
}

/// Unpin. A member pinned in its group (`extra.pinned`) stays a member and goes
/// right under the group's other pinned members, first among the unpinned ones;
/// any other group member is not pinned and stays (a tree pinned with its top
/// group unpins with it, and its members keep their own pins). A
/// workspace in the Pinned band (or a custom section) always goes to the top of
/// its own machine section (preserving selection order for a batch), rather
/// than returning to its original position. A group goes back where it was
/// pinned from when that place is still there, else to the top of its own
/// machine section.
pub(super) fn unpin(tx: &mut Tx, ids: &[ItemId]) -> Result<(), Refusal> {
    let mut non_workspaces = Vec::new();
    let mut workspaces_by_machine: Vec<(String, Vec<ItemId>)> = Vec::new();
    let mut seen_workspaces = HashSet::new();
    for id in ids {
        let item = tx.doc.item(id).ok_or(Refusal::UnknownItem)?;
        if item.pinned_in_group() || item.parent.is_some() || item.body.workspace().is_none() {
            non_workspaces.push(id.clone());
            continue;
        }
        let machine = unpin_machine(tx.doc, item).ok_or(Refusal::NoMachine)?;
        if tx
            .doc
            .section(&item.section)
            .is_some_and(|section| section.kind.machine() == Some(machine.as_str()))
        {
            continue;
        }
        if !seen_workspaces.insert(id.clone()) {
            continue;
        }
        if let Some((_, list)) = workspaces_by_machine.iter_mut().find(|(m, _)| m == &machine) {
            list.push(id.clone());
        } else {
            workspaces_by_machine.push((machine, vec![id.clone()]));
        }
    }
    let ordered;
    let non_workspaces = if non_workspaces.len() > 1 {
        ordered = unpin_order(tx.doc, &non_workspaces)?;
        &ordered
    } else {
        &non_workspaces
    };
    for id in non_workspaces {
        let item = tx.doc.item(id).ok_or(Refusal::UnknownItem)?;
        if item.pinned_in_group() {
            let (section, group) = (item.section.clone(), item.parent.clone());
            tx.edit_item(id, |item| {
                item.extra.remove(PINNED_IN_GROUP_KEY);
                Ok(())
            })?;
            let index =
                group.as_deref().map_or(0, |group| pinned_members(tx.doc, &section, group, id));
            let to = Target { section, parent: group, index: Some(index), ..Target::default() };
            place(tx, std::slice::from_ref(id), &to)?;
            continue;
        }
        // A member of a group that is not pinned in it is not pinned itself
        // (in a pinned tree, it is pinned with its top group): it stays.
        if item.parent.is_some() {
            continue;
        }
        let machine = unpin_machine(tx.doc, item).ok_or(Refusal::NoMachine)?;
        if tx
            .doc
            .section(&item.section)
            .is_some_and(|section| section.kind.machine() == Some(machine.as_str()))
        {
            continue;
        }
        let target = remembered_place(tx.doc, item, &machine);
        let target = match target {
            Some(target) => target,
            // Nowhere remembered: the top of its machine section, as Move to Top (Chief's default, 2026-10-20).
            None => Target {
                section: ensure_machine_section(tx, &machine),
                index: Some(0),
                ..Target::default()
            },
        };
        place(tx, std::slice::from_ref(id), &target)?;
    }
    for (machine, ws_ids) in workspaces_by_machine {
        let target = Target {
            section: ensure_machine_section(tx, &machine),
            index: Some(0),
            ..Target::default()
        };
        place(tx, &ws_ids, &target)?;
    }
    Ok(())
}

/// The machine Unpin returns `item` to: its workspaces' (a group's
/// members). A group with none (an empty saved group, kept when its
/// workspaces closed) goes back to the machine section it was pinned from,
/// else to the first machine section; it was refused (`no_machine`), so an
/// empty pinned group could never be unpinned.
fn unpin_machine(doc: &Doc, item: &Item) -> Option<String> {
    if let Some(machine) = doc.item_machine(item) {
        return Some(machine);
    }
    if !item.body.is_group() {
        return None;
    }
    let machine_of = |section: &Section| section.kind.machine().map(str::to_owned);
    item.extra
        .get(UNPIN_TO_KEY)
        .and_then(|place| place.get("section"))
        .and_then(Value::as_str)
        .and_then(|section| doc.section(section))
        .and_then(machine_of)
        .or_else(|| {
            // An empty subgroup can have left an already-pinned parent.
            // That parent's current tree identifies its machine better than
            // choosing the first machine in the document.
            let parent = item.extra.get(UNPIN_TO_KEY)?.get("parent")?.as_str()?;
            let parent = doc.item(parent)?;
            doc.section(&parent.section)
                .and_then(machine_of)
                .or_else(|| doc.item_machine(doc.root(parent)))
        })
        .or_else(|| {
            doc.sections()
                .iter()
                .filter(|section| section.kind.machine().is_some())
                .min_by(|a, b| a.order.cmp(&b.order))
                .and_then(machine_of)
        })
}

/// How many members of `group` other than `except` are pinned in it.
fn pinned_members(doc: &Doc, section: &str, group: &str, except: &str) -> i64 {
    let count = doc
        .list(section, Some(group))
        .filter(|child| child.id != except && child.pinned_in_group())
        .count();
    i64::try_from(count).unwrap_or(i64::MAX)
}

/// Where Unpin puts `item` back: its `extra.unpin_to` place, while that
/// section is `machine`'s own or holds its pinned group, the group (`parent`) is
/// still there in that section, and the neighbor it sat after still sits in
/// that same list. Nil: no place is remembered, or it is gone.
fn remembered_place(doc: &Doc, item: &Item, machine: &str) -> Option<Target> {
    let remembered = item.extra.get(UNPIN_TO_KEY)?;
    let saved_section = remembered.get("section")?.as_str()?;
    let (section, parent) = match remembered.get("parent").and_then(Value::as_str) {
        None => (saved_section, None),
        Some(group) => {
            let group = doc.item(group)?;
            if !group.body.is_group() {
                return None;
            }
            // The parent may have been pinned or unpinned since this item
            // left it, including earlier in the same batch Unpin. Follow its
            // identity; the shared validator still enforces machine and tree rules.
            (group.section.as_str(), Some(group.id.clone()))
        }
    };
    if doc.section(section)?.kind.machine() != Some(machine)
        && !(section == PINNED_SECTION_ID && parent.is_some())
    {
        return None;
    }
    let after = remembered.get("after").and_then(Value::as_str);
    let anchor = after.and_then(|id| doc.item(id)).filter(|anchor| {
        anchor.id != item.id && anchor.section == section && anchor.parent == parent
    });
    if after.is_some() && anchor.is_none() {
        return None;
    }

    // Separate Unpin operations can share one remembered anchor. If the first
    // sibling is restored with no high neighbor, its generated order key is
    // after the anchor but before the later sibling's saved key. Use the saved
    // key to stop before the first existing sibling that originally followed
    // this item; otherwise a later restore would be inserted before the first.
    let before = remembered.get("order").and_then(Value::as_str).and_then(|saved| {
        let list = doc.list_entries(section, parent.as_deref())?;
        let mut past_anchor = anchor.is_none();
        list.iter().find_map(|(order, id)| {
            if !past_anchor {
                past_anchor = anchor.is_some_and(|anchor| anchor.id == *id);
                return None;
            }
            (id != &item.id && order.as_str() >= saved).then_some(id.clone())
        })
    });
    let target = match before {
        Some(before) => {
            Target { section: section.into(), parent, before: Some(before), ..Target::default() }
        }
        None => match (remembered.get("order").is_some(), anchor) {
            // Every remaining sibling after the anchor was pinned, so this
            // item belongs at the end of the restored run.
            (true, _) => Target { section: section.into(), parent, ..Target::default() },
            (false, Some(anchor)) => Target {
                section: section.into(),
                parent,
                after: Some(anchor.id.clone()),
                ..Target::default()
            },
            (false, None) => {
                Target { section: section.into(), parent, index: Some(0), ..Target::default() }
            }
        },
    };
    validate_placement(
        doc,
        std::slice::from_ref(&item.id),
        &HashSet::from([item.id.clone()]),
        &target,
    )
    .ok()?;
    Some(target)
}
