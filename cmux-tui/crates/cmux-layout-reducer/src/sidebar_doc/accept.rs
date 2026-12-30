//! The drop acceptance table of one drag, computed once at drag begin: for
//! each visible row, whether the dragged items may land before it, into it
//! (a group or a section header) and after it, and the refusal shown when
//! none is allowed. Mouse moves only look rows up in this table.
//!
//! The rules are the reducer's (`place`): an app section takes nothing
//! (`provider_owned`), a group takes a group only while the tree stays within
//! [`MAX_GROUP_DEPTH`] levels (`nesting`), and a workspace or group of
//! machine A does not land in machine B's section or in a tree of machine
//! B's workspaces (`cross_machine`), but a loose workspace the list of
//! machine B holds already reorders among its loose rows. (Dropping a chat on
//! another machine's rows moves the chat there, which reads this refusal.) A row that is dragged, or anything under
//! a dragged group, refuses with `self`.
//!
//! A dragged group lands beside a row only at its own level or above
//! (`nesting`): the gap after a group's last member row looks like the gap
//! after the group, so taking the member row's parent there nested a group
//! the user only meant to reorder. It goes into a group through that group's
//! header (`into`), the one drop that highlights the group taking it.
//!
//! The top region is its own tier for workspaces and groups, as pinned
//! workspaces are in classic cmux (`pinned`): a drag never pins or unpins. A
//! pinned row is a workspace or group at the top level of a top section
//! (Pinned, or the Top section above it, which Add to Top fills). It lands
//! only at the top level of that same section, so it reorders there and never
//! crosses between Pinned and Top. Every other workspace or group is an
//! unpinned row, a member of a pinned group too (pinning-DESIGN rule 6: "a
//! member of a pinned tree is not pinned itself"): it lands in the list and
//! inside any group, pinned or not, and never at the top level of a top
//! section. So a workspace of the list dropped into a pinned group is its
//! member and not pinned, and a member dragged out of one is a plain
//! workspace of the list. A drag that holds both kinds, or pinned rows of two
//! top sections, refuses everywhere. Pin, Unpin and Add to Top are menu
//! actions. Links, tabs and apps are not in the tier.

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
struct Dragged<'a> {
    keys: HashSet<&'a str>,
    machines: HashSet<&'a str>,
    /// The machine section every dragged row sits loose in, when all are workspaces of one: they reorder there
    /// whatever their machine (a `cmux ssh` workspace listed among this Mac's rows).
    list: Option<&'a str>,
    group_height: usize,
    /// The parents a dragged group may land beside a row of: its own parent and
    /// every group above it, and the top level (`None`). `None` when no group is
    /// dragged (a workspace or link lands beside any row it is allowed by).
    group_levels: Option<HashSet<Option<&'a str>>>,
    /// Some dragged workspace or group is a pinned row (the top level of a top section).
    top: bool,
    /// The top sections the dragged pinned rows sit in: such a drag lands only in its one section.
    top_sections: HashSet<&'a str>,
    /// Some dragged workspace or group is not (a member of a pinned group and an unplaced live workspace count).
    below: bool,
}

/// Whether `item` is a pinned row: at the top level of a section of the top region. A member of a group there is
/// not (see the module doc).
fn is_top(doc: &Doc, item: &Item) -> bool {
    item.parent.is_none()
        && doc.section(&item.section).is_some_and(|section| matches!(section.region, Region::Top))
}

fn dragged<'a>(doc: &'a Doc, rows: &'a [Row], items: &'a [String]) -> Dragged<'a> {
    let mut result = Dragged {
        keys: HashSet::with_capacity(items.len()),
        machines: HashSet::new(),
        list: None,
        group_height: 0,
        group_levels: None,
        top: false,
        top_sections: HashSet::new(),
        below: false,
    };
    let mut lists = items.iter().map(|key| {
        doc.item(key)
            .filter(|item| item.parent.is_none() && item.body.workspace().is_some())
            .map(|item| item.section.as_str())
    });
    if let Some(Some(first)) = lists.next()
        && lists.all(|list| list == Some(first))
    {
        result.list = Some(first);
    }
    for key in items {
        result.keys.insert(key.as_str());
        if let Some(item) = doc.item(key) {
            if item.body.is_group() || item.body.workspace().is_some() {
                if is_top(doc, item) {
                    result.top = true;
                    result.top_sections.insert(item.section.as_str());
                } else {
                    result.below = true;
                }
            }
            if item.body.is_group() {
                result.group_height = result.group_height.max(doc.group_height(item));
                let mut levels: HashSet<Option<&'a str>> =
                    doc.ancestors(item).into_iter().map(|group| Some(group.id.as_str())).collect();
                levels.insert(None);
                result.group_levels = Some(match result.group_levels.take() {
                    Some(shared) => shared.intersection(&levels).copied().collect(),
                    None => levels,
                });
                for child in doc.descendants(item) {
                    result.keys.insert(child.id.as_str());
                }
            }
            if let Some(machine) = doc.item_machine_str(item) {
                result.machines.insert(machine);
            }
        } else {
            // An unplaced live workspace (its row has no item yet): never pinned, whether or not its row is found.
            result.below = true;
            if let Some(reference) =
                rows.iter().find(|row| row.key == *key).and_then(|row| row.reference.as_ref())
            {
                result.machines.insert(reference.session_id.as_str());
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
    dragged: &Dragged<'_>,
    group: &str,
    trees: &mut TreeMachines<'a>,
) -> Option<&'a str> {
    let root = doc.root(doc.item(group)?);
    *trees.entry(root.id.as_str()).or_insert_with(|| {
        doc.descendants(root)
            .into_iter()
            .filter(|child| !dragged.keys.contains(child.id.as_str()))
            .find_map(|child| child.body.workspace().map(|r| r.session_id.as_str()))
    })
}

/// Whether the dragged items may land among the children of `parent` (or at
/// the top level) of `section`.
fn can_place<'a>(
    doc: &'a Doc,
    dragged: &Dragged<'_>,
    section: &str,
    parent: Option<&str>,
    trees: &mut TreeMachines<'a>,
) -> Result<(), Refusal> {
    let Some(target) = doc.section(section) else {
        // A stand-in machine section (no stored section yet).
        return match section.strip_prefix(MACHINE_SECTION_PREFIX) {
            Some(_) if dragged.top => Err(Refusal::Pinned),
            Some(session) if dragged.machines.iter().all(|&m| m == session) => Ok(()),
            Some(_) => Err(Refusal::CrossMachine),
            None => Err(Refusal::UnknownSection),
        };
    };
    if matches!(target.kind, SectionKind::App { .. }) {
        return Err(Refusal::ProviderOwned);
    }
    // The top tier: a workspace or group lands only in its own tier (see the module doc). The tier is the top
    // level of a top section; inside a group there (a pinned group's members) is not.
    let into_top = matches!(target.region, Region::Top) && parent.is_none();
    if (into_top && dragged.below) || (!into_top && dragged.top) {
        return Err(Refusal::Pinned);
    }
    // A top drag stays in its own top section: Pinned and Top never trade a workspace by a drag.
    if dragged.top
        && !(dragged.top_sections.len() == 1 && dragged.top_sections.contains(target.id.as_str()))
    {
        return Err(Refusal::Pinned);
    }
    if let Some(machine) = target.kind.machine()
        && dragged.machines.iter().any(|&m| m != machine)
        && !(parent.is_none() && dragged.list == Some(section))
    {
        return Err(Refusal::CrossMachine);
    }
    if let Some(parent) = parent {
        if dragged.group_height > 0 {
            let level = doc.item(parent).map_or(MAX_GROUP_DEPTH, |group| doc.group_level(group));
            if level.saturating_add(dragged.group_height) > MAX_GROUP_DEPTH {
                return Err(Refusal::Nesting);
            }
        }
        if dragged.machines.len() > 1 {
            return Err(Refusal::CrossMachine);
        }
        if let Some(group_machine) = group_machine(doc, dragged, parent, trees)
            && dragged.machines.iter().any(|&m| m != group_machine)
        {
            return Err(Refusal::CrossMachine);
        }
    }
    Ok(())
}

/// Whether a dragged group may land beside a row whose parent is `parent`: only
/// at its own level or above, never one level in by a gap (see the module doc).
fn beside(dragged: &Dragged<'_>, parent: Option<&str>) -> Result<(), Refusal> {
    match &dragged.group_levels {
        Some(levels) if !levels.contains(&parent) => Err(Refusal::Nesting),
        _ => Ok(()),
    }
}

/// The acceptance of every row for dragging `items` (item ids, or the row
/// keys of unplaced live workspaces).
pub fn drag_begin(doc: &Doc, rows: &[Row], items: &[String]) -> BTreeMap<String, Acceptance> {
    let dragged = dragged(doc, rows, items);
    let mut trees = TreeMachines::new();
    let mut table = BTreeMap::new();
    for row in rows {
        if dragged.keys.contains(row.key.as_str())
            || row.parent.as_deref().is_some_and(|parent| dragged.keys.contains(parent))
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
        let (sides, into) = if matches!(row.kind.as_str(), "section" | "app_section") {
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
        let refusal = match (&sides, &into) {
            (Err(side), Err(inner)) => {
                let reason = if *side == Refusal::InvalidTarget { *inner } else { *side };
                Some(reason.as_str().to_string())
            }
            _ => None,
        };
        table.insert(
            row.key.clone(),
            Acceptance { before: sides.is_ok(), into: into.is_ok(), after: sides.is_ok(), refusal },
        );
    }
    table
}
