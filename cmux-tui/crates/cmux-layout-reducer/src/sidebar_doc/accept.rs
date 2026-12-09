//! The drop acceptance table of one drag, computed once at drag begin: for
//! each visible row, whether the dragged items may land before it, into it
//! (a group or a section header) and after it, and the refusal shown when
//! none is allowed. Mouse moves only look rows up in this table.
//!
//! All section roles, item tiers, and cross-tier rules are modeled exhaustively
//! in [`super::state`] (`SectionRole`, `ItemPinState`, `DragTier`, `DropDestination`)
//! so acceptance and [`super::reduce`] share one source of truth.

use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize};

use super::doc::Doc;
use super::model::*;
use super::state::{DragTier, DraggedArchiveKind, DraggedPinKind, DropDestination, ItemPinState};
use super::view::Row;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Acceptance {
    pub before: bool,
    pub into: bool,
    pub after: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub clamped: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refusal: Option<String>,
}

/// What is dragged: its keys, machines, group nesting height, allowed beside levels,
/// and aggregate typestate tier (`DragTier`).
struct Dragged<'a> {
    keys: HashSet<String>,
    machines: HashSet<String>,
    group_height: usize,
    /// The parents a dragged group may land beside a row of: its own parent and
    /// every group above it, and the top level (`None`). `None` when no group is
    /// dragged (a workspace or link lands beside any row it is allowed by).
    group_levels: Option<HashSet<Option<String>>>,
    tier: DragTier<'a>,
    pin_kind: DraggedPinKind,
    archive_kind: DraggedArchiveKind,
}

fn dragged<'a>(doc: &'a Doc, rows: &[Row], items: &[String]) -> Dragged<'a> {
    let mut result = Dragged {
        keys: HashSet::new(),
        machines: HashSet::new(),
        group_height: 0,
        group_levels: None,
        tier: DragTier::Untiered,
        pin_kind: DraggedPinKind::None,
        archive_kind: DraggedArchiveKind::None,
    };
    for key in items {
        result.keys.insert(key.clone());
        if let Some(item) = doc.item(key) {
            let state = ItemPinState::classify(doc, item);
            result.tier = result.tier.combine(state);
            result.pin_kind = result.pin_kind.combine(state, item.body.workspace().is_some());
            result.archive_kind = result.archive_kind.combine(item.archived());
            if item.body.is_group() {
                result.group_height = result.group_height.max(doc.group_height(item));
                let mut levels: HashSet<Option<String>> =
                    doc.ancestors(item).into_iter().map(|group| Some(group.id.clone())).collect();
                levels.insert(None);
                result.group_levels = Some(match result.group_levels.take() {
                    Some(shared) => shared.intersection(&levels).cloned().collect(),
                    None => levels,
                });
                for child in doc.descendants(item) {
                    result.keys.insert(child.id.clone());
                }
            }
            if let Some(machine) = doc.item_machine(item) {
                result.machines.insert(machine);
            }
        } else {
            // An unplaced live workspace (its row has no item yet): unpinned active top-level.
            result.tier = result.tier.combine(ItemPinState::UnpinnedTopLevel);
            result.pin_kind = result.pin_kind.combine(ItemPinState::UnpinnedTopLevel, true);
            result.archive_kind = result.archive_kind.combine(false);
            if let Some(reference) =
                rows.iter().find(|row| row.key == *key).and_then(|row| row.reference.as_ref())
            {
                result.machines.insert(reference.session_id.clone());
            }
        }
    }
    result
}

/// The machine of each group tree one drag has asked about, by root id.
type TreeMachines<'a> = HashMap<&'a str, Option<&'a str>>;

/// The machine of a group's tree, from its first workspace that is not
/// dragged. Every row of a tree asks the same question, so the answer is
/// kept per root (`trees`): one walk per tree, not one per row (base: a drag
/// start walked a 100-member group once for each of its rows).
fn group_machine<'a>(
    doc: &'a Doc,
    dragged: &Dragged<'a>,
    group: &str,
    trees: &mut TreeMachines<'a>,
) -> Option<&'a str> {
    let root = doc.root(doc.item(group)?);
    *trees.entry(root.id.as_str()).or_insert_with(|| {
        doc.descendants(root)
            .into_iter()
            .filter(|child| !dragged.keys.contains(&child.id))
            .find_map(|child| child.body.workspace().map(|r| r.session_id.as_str()))
    })
}

/// Whether the dragged items may land among the children of `parent` (or at
/// the top level) of `section`.
fn can_place<'a>(
    doc: &'a Doc,
    dragged: &Dragged<'a>,
    section: &'a str,
    parent: Option<&'a str>,
    trees: &mut TreeMachines<'a>,
) -> Result<(), Refusal> {
    let dest = DropDestination::classify(doc, section, parent).ok_or(Refusal::UnknownSection)?;
    dragged.tier.check_destination(dest)?;
    if let Some(machine) = dest.section_role().machine()
        && dragged.machines.iter().any(|m| m != machine)
    {
        return Err(Refusal::CrossMachine);
    }
    if let Some(parent) = parent {
        if dragged.group_height > 0 {
            let level = doc.item(parent).map_or(MAX_GROUP_DEPTH, |group| doc.group_level(group));
            if level + dragged.group_height > MAX_GROUP_DEPTH {
                return Err(Refusal::Nesting);
            }
        }
        if dragged.machines.len() > 1 {
            return Err(Refusal::CrossMachine);
        }
        if let Some(group_machine) = group_machine(doc, dragged, parent, trees)
            && dragged.machines.iter().any(|m| m != group_machine)
        {
            return Err(Refusal::CrossMachine);
        }
    }
    Ok(())
}

/// Whether a dragged group may land beside a row whose parent is `parent`: only
/// at its own level or above, never one level in by a gap.
fn beside(dragged: &Dragged<'_>, parent: Option<&str>) -> Result<(), Refusal> {
    match &dragged.group_levels {
        Some(levels) if !levels.contains(&parent.map(str::to_string)) => Err(Refusal::Nesting),
        _ => Ok(()),
    }
}

/// The acceptance of every row for dragging `items` (item ids, or the row
/// keys of unplaced live workspaces).
pub fn drag_begin(doc: &Doc, rows: &[Row], items: &[String]) -> BTreeMap<String, Acceptance> {
    let dragged = dragged(doc, rows, items);
    let mut trees = TreeMachines::new();
    let mut table = BTreeMap::new();
    // Precompute each container's `(pinned_count, active_end, total)` and each staying item's
    // sibling index (skipping dragged items) so `container_sibling_sides` runs in O(1) per row.
    type ContainerKey<'a> = (&'a str, Option<&'a str>);
    let mut container_bounds: HashMap<ContainerKey<'_>, (usize, usize, usize)> = HashMap::new();
    let mut sibling_index: HashMap<&str, usize> = HashMap::new();
    for row in rows {
        if row.kind == "section" {
            continue;
        }
        let key: ContainerKey<'_> = (row.section.as_str(), row.parent.as_deref());
        if container_bounds.contains_key(&key) {
            continue;
        }
        let mut idx = 0usize;
        let mut pinned = 0usize;
        let mut active_end = 0usize;
        for item in doc.list(key.0, key.1) {
            if dragged.keys.contains(&item.id) {
                continue;
            }
            if key.1.is_some() && item.pinned_in_group() {
                pinned += 1;
            }
            if !item.archived() {
                active_end += 1;
            }
            sibling_index.insert(item.id.as_str(), idx);
            idx += 1;
        }
        container_bounds.insert(key, (pinned, active_end, idx));
    }
    for row in rows {
        if dragged.keys.contains(&row.key)
            || row.parent.as_ref().is_some_and(|parent| dragged.keys.contains(parent))
        {
            table.insert(
                row.key.clone(),
                Acceptance {
                    before: false,
                    into: false,
                    after: false,
                    clamped: false,
                    refusal: Some("self".into()),
                },
            );
            continue;
        }
        let (sides, into) = if row.kind == "section" {
            (Err(Refusal::InvalidTarget), can_place(doc, &dragged, &row.section, None, &mut trees))
        } else {
            let sides = beside(&dragged, row.parent.as_deref()).and_then(|()| {
                can_place(doc, &dragged, &row.section, row.parent.as_deref(), &mut trees)
            });
            let into = if row.kind == "group" && row.item.is_some() {
                can_place(doc, &dragged, &row.section, Some(&row.key), &mut trees)
            } else {
                Err(Refusal::InvalidTarget)
            };
            (sides, into)
        };
        let (before, after) = if sides.is_ok() {
            let ckey = (row.section.as_str(), row.parent.as_deref());
            if let Some(&idx) = sibling_index.get(row.key.as_str())
                && let Some(&(pinned_count, active_end, total)) = container_bounds.get(&ckey)
            {
                let in_group = row.parent.is_some();
                let into_pinned_band = !in_group && row.section == PINNED_SECTION_ID;
                dragged.pin_kind.container_sibling_sides(
                    dragged.archive_kind,
                    idx,
                    pinned_count,
                    active_end,
                    total,
                    in_group,
                    into_pinned_band,
                )
            } else {
                (true, true)
            }
        } else {
            (false, false)
        };
        let refusal = match (&sides, &into) {
            (Err(side), Err(inner)) => {
                let reason = if *side == Refusal::InvalidTarget { *inner } else { *side };
                Some(reason.as_str().to_string())
            }
            _ => None,
        };
        let clamped = sides.is_ok() && (!before || !after);
        table.insert(
            row.key.clone(),
            Acceptance { before, into: into.is_ok(), after, clamped, refusal },
        );
    }
    // Untitled drop-target sections (Pinned — even before `sec_pinned` has been created — and
    // single-machine sections) emit no `Row::Section` header in `view`, so empty-section drop
    // zones ("Drop here to pin", empty machine list) query their acceptance by section id directly.
    if !table.contains_key(PINNED_SECTION_ID) {
        let into = can_place(doc, &dragged, PINNED_SECTION_ID, None, &mut trees);
        table.insert(
            PINNED_SECTION_ID.into(),
            Acceptance {
                before: false,
                into: into.is_ok(),
                after: false,
                clamped: false,
                refusal: into.err().map(|reason| reason.as_str().to_string()),
            },
        );
    }
    for section in doc.sections() {
        if section.kind.machine().is_none() || table.contains_key(&section.id) {
            continue;
        }
        let into = can_place(doc, &dragged, &section.id, None, &mut trees);
        table.insert(
            section.id.clone(),
            Acceptance {
                before: false,
                into: into.is_ok(),
                after: false,
                clamped: false,
                refusal: into.err().map(|reason| reason.as_str().to_string()),
            },
        );
    }
    table
}
