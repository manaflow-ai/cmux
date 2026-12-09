//! The drop acceptance table of one drag, computed once at drag begin: for
//! each visible row, whether the dragged items may land before it, into it
//! (a group or a section header) and after it, and the refusal shown when
//! none is allowed. Mouse moves only look rows up in this table.
//!
//! The rules are the reducer's (`place`): an app section takes nothing
//! (`provider_owned`), a group takes a group only while the tree stays within
//! [`MAX_GROUP_DEPTH`] levels (`nesting`), and a workspace or group of
//! machine A does not land in machine B's section or in a tree of machine
//! B's workspaces (`cross_machine`). A row that is dragged, or anything under
//! a dragged group, refuses with `self`.
//!
//! A dragged group lands beside a row only at its own level or above
//! (`nesting`): the gap after a group's last member row looks like the gap
//! after the group, so taking the member row's parent there nested a group
//! the user only meant to reorder. It goes into a group through that group's
//! header (`into`), the one drop that highlights the group taking it.
//!
//! The top region is its own tier for workspaces and groups, as pinned
//! workspaces are in classic cmux (`pinned`): a drag never pins a row and
//! never takes a pinned row out of its tier. A pinned row is a workspace or
//! group at the top level of a top section (Pinned, or the Top section above
//! it, which Add to Top fills). It never lands in the list, in a group of the
//! list or in the other top section, and no other row lands at the top level
//! of a top section. Pin, Unpin and Add to Top are menu actions.
//!
//! Inside the Pinned band a pinned workspace also moves into the band's
//! groups and back, and is pinned at both ends: at the band's top level its
//! place says so, inside a group the member carries the pin mark
//! ([`Item::pinned_in_group`]). So a workspace from the band's top level is
//! taken onto a pinned group's header (open, folded or empty) and at the gaps
//! between its members, and a member carrying the mark in one of the band's
//! groups is taken at the band's top level, where its place pins it again;
//! the two move in one drag. A group lists its pinned members first, so the
//! reducer rests the row with them (`pinned_side`): last of them from the
//! header or from a gap under them. The gap after a group's last member, when
//! that member is not pinned, is not the group's for these rows: there the
//! drop is the band's own, after the group, as it was (the end of the pinned
//! rows stays one pointer move from a group that ends them).
//!
//! Every other workspace or group is an unpinned row, an unmarked member of a
//! pinned group too (pinning-DESIGN rule 6: "a member of a pinned tree is not
//! pinned itself"): it lands in the list and inside any group, pinned or not,
//! and never at the top level of a top section.
//!
//! A drag never unpins. A member carrying the mark, in a group of the list or
//! of the band, goes into any other group and keeps its mark there. The top
//! level of a list holds no pin, and a move there drops the mark (`place`), so
//! no row beside a list's top level takes it, nor a machine section's header
//! (`pinned`): it leaves its group for the list by Unpin. A drag that holds a
//! marked member and plain rows is refused there too.
//!
//! Any other drag that holds a pinned row and an unpinned one, or pinned rows
//! of two top sections, refuses everywhere. Links, tabs and apps are not in
//! the tier.
//!
//! A drag does not change whether a row is archived either. An archived item
//! lists after its unarchived siblings, and the reducer keeps the two runs
//! apart: an archived row dropped among the unarchived rows of a list is put
//! under the list's last unarchived row instead (`archived_side`), far from
//! the gap the drag showed and often out of sight. So a drag that holds an
//! archived item is taken only where it will rest: at the gaps of the
//! archived run of a list or of a group (after its last unarchived row, and
//! beside its archived rows), and on a group's or a section's header, which
//! puts it in that run. Every other gap refuses it (`archived`): it comes out
//! of the archived run by Unarchive. A drag that holds archived and
//! unarchived rows is taken at the one gap where both runs meet. Inside an
//! archived group, or a group under one, every gap takes such a drag: the
//! place asked for is the group, which archived and unarchived rows alike
//! join, and an archived row rests at the group's end.

use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize};

use super::doc::Doc;
use super::model::*;
use super::view::Row;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Acceptance {
    pub before: bool,
    pub into: bool,
    pub after: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refusal: Option<String>,
}

/// What is dragged: its machine, and the most levels of groups one
/// dragged item holds (0: no group).
struct Dragged {
    keys: HashSet<String>,
    machines: HashSet<String>,
    group_height: usize,
    /// The parents a dragged group may land beside a row of: its own parent and
    /// every group above it, and the top level (`None`). `None` when no group is
    /// dragged (a workspace or link lands beside any row it is allowed by).
    group_levels: Option<HashSet<Option<String>>>,
    /// Some dragged workspace or group is a pinned row (the top level of a top section).
    top: bool,
    /// The top sections the dragged pinned rows sit in: such a drag lands only in its one section.
    top_sections: HashSet<String>,
    /// Some dragged workspace or group is not (a member of a pinned group and an unplaced live workspace count).
    below: bool,
    /// Every dragged workspace or group is a pinned workspace of the Pinned band ([`band_pin`]): the drag moves
    /// between the band's top level and its groups.
    band_pins: bool,
    /// Some dragged workspace carries the pin mark inside its group ([`Item::pinned_in_group`]): the top level
    /// of a list, where the mark would be dropped, does not take the drag.
    marked: bool,
    /// Some dragged item is archived: the drag is taken only where an archived row rests (see the module doc).
    archived: bool,
    /// Some dragged item is not archived (an unplaced live workspace counts).
    unarchived: bool,
}

/// Whether `item` is a pinned row: at the top level of a section of the top region. A member of a group there is
/// not (see the module doc).
fn is_top(doc: &Doc, item: &Item) -> bool {
    item.parent.is_none()
        && doc.section(&item.section).is_some_and(|section| matches!(section.region, Region::Top))
}

/// Whether `item` is a pinned workspace of the Pinned band: at its top level, or a member of one of its groups
/// carrying the pin mark. A move inside the band keeps it pinned at either place (see the module doc).
fn band_pin(item: &Item) -> bool {
    item.section == PINNED_SECTION_ID
        && item.body.workspace().is_some()
        && (item.parent.is_none() || item.pinned_in_group())
}

fn dragged(doc: &Doc, rows: &[Row], items: &[String]) -> Dragged {
    let mut result = Dragged {
        keys: HashSet::new(),
        machines: HashSet::new(),
        group_height: 0,
        group_levels: None,
        top: false,
        top_sections: HashSet::new(),
        below: false,
        band_pins: false,
        marked: false,
        archived: false,
        unarchived: false,
    };
    // The dragged workspaces and groups, and how many of them are pinned workspaces of the band.
    let (mut tiered, mut band_pins) = (0usize, 0usize);
    for key in items {
        result.keys.insert(key.clone());
        if let Some(item) = doc.item(key) {
            if item.archived() {
                result.archived = true;
            } else {
                result.unarchived = true;
            }
            if item.body.is_group() || item.body.workspace().is_some() {
                tiered += 1;
                band_pins += usize::from(band_pin(item));
                result.marked |= item.body.workspace().is_some() && item.pinned_in_group();
                if is_top(doc, item) {
                    result.top = true;
                    result.top_sections.insert(item.section.clone());
                } else {
                    result.below = true;
                }
            }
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
            // An unplaced live workspace (its row has no item yet): never pinned, whether or not its row is found.
            result.below = true;
            result.unarchived = true;
            tiered += 1;
            if let Some(reference) =
                rows.iter().find(|row| row.key == *key).and_then(|row| row.reference.as_ref())
            {
                result.machines.insert(reference.session_id.clone());
            }
        }
    }
    result.band_pins = tiered > 0 && band_pins == tiered;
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
    dragged: &Dragged,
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
    dragged: &Dragged,
    section: &str,
    parent: Option<&str>,
    trees: &mut TreeMachines<'a>,
) -> Result<(), Refusal> {
    let Some(target) = doc.section(section) else {
        // A stand-in machine section (no stored section yet).
        return match section.strip_prefix(MACHINE_SECTION_PREFIX) {
            Some(_) if dragged.top || dragged.marked => Err(Refusal::Pinned),
            Some(session) if dragged.machines.iter().all(|m| m == session) => Ok(()),
            Some(_) => Err(Refusal::CrossMachine),
            None => Err(Refusal::UnknownSection),
        };
    };
    if matches!(target.kind, SectionKind::App { .. }) {
        return Err(Refusal::ProviderOwned);
    }
    // The top tier: a workspace or group lands only in its own tier (see the module doc). The tier is the top
    // level of a top section; inside a group there (a pinned group's members) is not. The Pinned band's own
    // pinned workspaces move between the two inside the band, pinned at both.
    let into_top = matches!(target.region, Region::Top) && parent.is_none();
    let within_band = dragged.band_pins && target.id == PINNED_SECTION_ID;
    if !within_band && ((into_top && dragged.below) || (!into_top && dragged.top)) {
        return Err(Refusal::Pinned);
    }
    // A drag never unpins: the top level of a list holds no pin, so it takes no member carrying the mark.
    if dragged.marked && parent.is_none() && !into_top {
        return Err(Refusal::Pinned);
    }
    // A top drag stays in its own top section: Pinned and Top never trade a workspace by a drag.
    if dragged.top
        && !(dragged.top_sections.len() == 1 && dragged.top_sections.contains(target.id.as_str()))
    {
        return Err(Refusal::Pinned);
    }
    if let Some(machine) = target.kind.machine()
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
/// at its own level or above, never one level in by a gap (see the module doc).
fn beside(dragged: &Dragged, parent: Option<&str>) -> Result<(), Refusal> {
    match &dragged.group_levels {
        Some(levels) if !levels.contains(&parent.map(str::to_string)) => Err(Refusal::Nesting),
        _ => Ok(()),
    }
}

/// The last member of each group one drag has asked about, the dragged rows aside (`None`: no other member).
type LastMembers<'a> = HashMap<&'a str, Option<&'a str>>;

/// Whether the gap after the member row `row` of `group`, one of the Pinned band's groups, takes the band's
/// pinned workspaces. Every gap between two members does, and the gap after a pinned member; the gap after a
/// last member that is not pinned is the band's own gap after the group (see the module doc). Every member row
/// of a group asks, so its last member is kept per group (`lasts`): one walk per group, not one per row.
fn after_in_band_group<'a>(
    doc: &'a Doc,
    dragged: &Dragged,
    row: &'a Row,
    group: &'a str,
    lasts: &mut LastMembers<'a>,
) -> bool {
    let id = row.item.as_deref().unwrap_or(row.key.as_str());
    let last = *lasts.entry(group).or_insert_with(|| {
        doc.list(&row.section, Some(group))
            .rev()
            .find(|member| !dragged.keys.contains(&member.id))
            .map(|member| member.id.as_str())
    });
    last != Some(id) || doc.item(id).is_some_and(Item::pinned_in_group)
}

/// What the rows of one sibling list take of a drag that holds an archived item.
#[derive(Clone, Copy)]
enum ArchivedRun<'a> {
    /// The members of an archived group, or of a group under one: every gap.
    Whole,
    /// Any other list: where its archived run starts, the dragged rows aside. Its last unarchived item and its
    /// first archived one (`None`: the list has none).
    From(Option<&'a str>, Option<&'a str>),
}

/// The archived run of each sibling list one drag has asked about.
type ArchivedRuns<'a> = HashMap<(&'a str, Option<&'a str>), ArchivedRun<'a>>;

/// Whether `parent` is an archived group or a group under one.
fn in_archived_group(doc: &Doc, parent: Option<&str>) -> bool {
    let Some(group) = parent.and_then(|id| doc.item(id)) else { return false };
    group.archived() || doc.ancestors(group).iter().any(|above| above.archived())
}

/// Whether the gaps before and after `row` take a drag that holds an archived item: the gaps where the
/// reducer rests it (`archived_side`), so the row lands where the gap showed. An archived row rests after the
/// last unarchived sibling and beside any archived one; with unarchived rows in the same drag, which rest
/// before the first archived sibling, only the gap where the two runs meet takes both. Among the members of an
/// archived group every gap takes the drag: the place asked for is the group, and the row joins it. A row with
/// no item (an unplaced live workspace) is in no list yet and takes neither. Every row of a list asks, so the
/// answer for its list is kept (`runs`): one walk up the run per list, not one per row.
fn archived_gaps<'a>(
    doc: &'a Doc,
    dragged: &Dragged,
    row: &'a Row,
    runs: &mut ArchivedRuns<'a>,
) -> (bool, bool) {
    let Some(id) = row.item.as_deref() else { return (false, false) };
    let list = (row.section.as_str(), row.parent.as_deref());
    let run = *runs.entry(list).or_insert_with(|| {
        if in_archived_group(doc, list.1) {
            return ArchivedRun::Whole;
        }
        let mut first_archived = None;
        for sibling in doc.list(list.0, list.1).rev() {
            if dragged.keys.contains(&sibling.id) {
                continue;
            }
            if !sibling.archived() {
                return ArchivedRun::From(Some(sibling.id.as_str()), first_archived);
            }
            first_archived = Some(sibling.id.as_str());
        }
        ArchivedRun::From(None, first_archived)
    });
    let ArchivedRun::From(last_unarchived, first_archived) = run else { return (true, true) };
    let (meets_before, meets_after) = (first_archived == Some(id), last_unarchived == Some(id));
    if dragged.unarchived {
        return (meets_before, meets_after);
    }
    let archived = doc.item(id).is_some_and(Item::archived);
    (archived, archived || meets_after)
}

/// The acceptance of every row for dragging `items` (item ids, or the row
/// keys of unplaced live workspaces).
pub fn drag_begin(doc: &Doc, rows: &[Row], items: &[String]) -> BTreeMap<String, Acceptance> {
    let dragged = dragged(doc, rows, items);
    let mut trees = TreeMachines::new();
    let mut lasts = LastMembers::new();
    let mut runs = ArchivedRuns::new();
    let mut table = BTreeMap::new();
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
        // An archived row among the rows of a list: only the gaps of the list's archived run, and every gap
        // among the members of an archived group.
        let rests = if dragged.archived && sides.is_ok() {
            archived_gaps(doc, &dragged, row, &mut runs)
        } else {
            (true, true)
        };
        // The band's pinned workspaces among the members of one of the band's groups: every gap but the one
        // after a last member that is not pinned, which is the band's gap after the group.
        let after = sides.is_ok()
            && rests.1
            && match row.parent.as_deref() {
                Some(group) if dragged.band_pins && row.section == PINNED_SECTION_ID => {
                    after_in_band_group(doc, &dragged, row, group, &mut lasts)
                }
                _ => true,
            };
        let refusal = match (&sides, &into) {
            (Err(side), Err(inner)) => {
                let reason = if *side == Refusal::InvalidTarget { *inner } else { *side };
                Some(reason.as_str().to_string())
            }
            (Ok(()), Err(_)) if rests == (false, false) => {
                Some(Refusal::Archived.as_str().to_string())
            }
            _ => None,
        };
        table.insert(
            row.key.clone(),
            Acceptance { before: sides.is_ok() && rests.0, into: into.is_ok(), after, refusal },
        );
    }
    table
}

#[cfg(test)]
#[path = "accept_archived_tests.rs"]
mod archived_tests;
