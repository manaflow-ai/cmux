//! A workspace drag's one pass over its sections and its base's rows (`sidebar_drag_look`), moved out of
//! Swift's `SidebarDragLook.init`: which rows the drag moves and where they leave from, each group's place,
//! the groups that hold subgroups, the sections whose node count `make` does not draw (a group under a
//! collapsed one, or the archive split), the groups near the Archive, the loose rows each section loses,
//! each section's run of base rows, and whether a workspace is listed twice or a section left empty. The
//! app keeps the splice that lays the rows out.

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

/// One workspace of a group, as the pass reads it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Member {
    pub id: String,
    #[serde(default)]
    pub archived: bool,
}

/// A section's node, as the pass reads it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Node {
    #[serde(rename_all = "camelCase")]
    Workspace {
        id: String,
        #[serde(default)]
        archived: bool,
    },
    #[serde(rename_all = "camelCase")]
    Group {
        id: String,
        #[serde(default)]
        parent: Option<String>,
        #[serde(default)]
        collapsed: bool,
        #[serde(default)]
        archived: bool,
        #[serde(default)]
        workspaces: Vec<Member>,
        /// Whether any item of the group is archived.
        #[serde(default)]
        item_archived: bool,
    },
    #[serde(rename_all = "camelCase")]
    Item {
        #[serde(default)]
        archived: bool,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Section {
    /// Whether the archive split takes nodes out of this section (archived rows hidden, and not Pinned).
    #[serde(default)]
    pub splits: bool,
    pub nodes: Vec<Node>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    /// Whether the list leaves archived rows out (`SidebarLayout.hidesArchived`).
    #[serde(default)]
    pub archive: bool,
    /// The active workspace, which the archive split keeps.
    #[serde(default)]
    pub active: Option<String>,
    /// The dragged workspaces.
    pub moving: Vec<String>,
    pub sections: Vec<Section>,
    /// Each base row's section, as a number the app gives each distinct section of the rows.
    pub row_sections: Vec<u32>,
}

/// A dragged workspace: its section, its node, and its index among the group's workspaces (none: a loose row).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Moving {
    pub section: usize,
    pub node: usize,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub member: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Place {
    pub id: String,
    pub section: usize,
    pub node: usize,
}

/// A section's rows in the base, `lower..upper`, where they are one run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Run {
    pub section: u32,
    pub lower: usize,
    pub upper: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Leaving {
    pub section: usize,
    pub count: usize,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reply {
    /// The dragged workspaces in document order.
    pub moving: Vec<Moving>,
    /// Each group's section and node (the last one listed wins, as a Swift dictionary's assignment does).
    pub groups: Vec<Place>,
    /// The groups a group of the list sits in, sorted.
    pub subgroup_parents: Vec<String>,
    /// Section indices whose node count `make` does not draw, sorted.
    pub hiding_sections: Vec<usize>,
    /// Groups near the Archive (archived, holding an archived row, or in such a group), sorted.
    pub archive_bound: Vec<String>,
    /// The loose dragged rows each section loses, by section.
    pub loose_leaving: Vec<Leaving>,
    /// Each section's rows in the base, by the row section number.
    pub section_rows: Vec<Run>,
    /// A workspace listed twice.
    pub repeats: bool,
    /// The move takes every node of a section.
    pub empties_a_section: bool,
}

pub fn respond(request: &Request) -> Reply {
    let wanted: HashSet<&str> = request.moving.iter().map(String::as_str).collect();
    let active = request.active.as_deref();
    let mut seen: HashSet<&str> = HashSet::new();
    let mut reply = Reply::default();
    let mut groups: HashMap<&str, (usize, usize)> = HashMap::new();
    let mut group_order: Vec<&str> = Vec::new();
    let mut parents: HashSet<&str> = HashSet::new();
    let mut hiding: HashSet<usize> = HashSet::new();
    let mut bound: HashSet<&str> = HashSet::new();
    let mut loose: Vec<usize> = vec![0; request.sections.len()];
    for (s, section) in request.sections.iter().enumerate() {
        let mut hidden: HashSet<&str> = HashSet::new();
        let splits = section.splits;
        let mut leaves_whole: HashSet<&str> = HashSet::new();
        for (n, node) in section.nodes.iter().enumerate() {
            match node {
                Node::Workspace { id, archived } => {
                    if splits && *archived && Some(id.as_str()) != active {
                        hiding.insert(s);
                    }
                    if !seen.insert(id) {
                        reply.repeats = true;
                    }
                    if wanted.contains(id.as_str()) {
                        reply.moving.push(Moving { section: s, node: n, member: None });
                        if let Some(count) = loose.get_mut(s) {
                            {
                                let __v = count;
                                *__v = __v.saturating_add(1);
                            };
                        }
                    }
                }
                Node::Group { id, parent, collapsed, archived, workspaces, item_archived } => {
                    let id = id.as_str();
                    if groups.insert(id, (s, n)).is_none() {
                        group_order.push(id);
                    }
                    if let Some(parent) = parent.as_deref() {
                        parents.insert(parent);
                        if hidden.contains(parent) {
                            hidden.insert(id);
                            hiding.insert(s);
                        }
                    }
                    if *collapsed {
                        hidden.insert(id);
                    }
                    let in_bound = parent.as_deref().is_some_and(|p| bound.contains(p));
                    if request.archive
                        && (*archived
                            || workspaces.iter().any(|w| w.archived)
                            || *item_archived
                            || in_bound)
                    {
                        bound.insert(id);
                    }
                    let in_whole = parent.as_deref().is_some_and(|p| leaves_whole.contains(p));
                    if splits
                        && (*archived
                            || (!workspaces.is_empty() && workspaces.iter().all(|w| w.archived))
                            || in_whole)
                    {
                        leaves_whole.insert(id);
                        hiding.insert(s);
                    }
                    for (m, ws) in workspaces.iter().enumerate() {
                        if !seen.insert(&ws.id) {
                            reply.repeats = true;
                        }
                        if wanted.contains(ws.id.as_str()) {
                            reply.moving.push(Moving { section: s, node: n, member: Some(m) });
                        }
                    }
                }
                Node::Item { archived } => {
                    if splits && *archived {
                        hiding.insert(s);
                    }
                }
            }
        }
    }
    // Each section's rows: a section whose rows are not one run has none.
    let rows = &request.row_sections;
    let mut runs: Vec<Run> = Vec::new();
    let mut index: HashMap<u32, usize> = HashMap::new();
    let mut broken: HashSet<u32> = HashSet::new();
    let mut i = 0;
    while let Some(&id) = rows.get(i) {
        let mut j = i.saturating_add(1);
        while rows.get(j) == Some(&id) {
            j = j.saturating_add(1);
        }
        if let std::collections::hash_map::Entry::Vacant(e) = index.entry(id) {
            e.insert(runs.len());
            runs.push(Run { section: id, lower: i, upper: j });
        } else {
            broken.insert(id);
        }
        i = j;
    }
    runs.retain(|r| !broken.contains(&r.section));
    reply.section_rows = runs;
    reply.empties_a_section = loose
        .iter()
        .zip(&request.sections)
        .any(|(&count, section)| count > 0 && section.nodes.len() == count);
    reply.loose_leaving = loose
        .iter()
        .enumerate()
        .filter(|&(_, &count)| count > 0)
        .map(|(section, &count)| Leaving { section, count })
        .collect();
    reply.groups = group_order
        .into_iter()
        .filter_map(|id| {
            let &(section, node) = groups.get(id)?;
            Some(Place { id: id.to_string(), section, node })
        })
        .collect();
    let sorted = |set: HashSet<&str>| {
        let mut v: Vec<String> = set.into_iter().map(str::to_string).collect();
        v.sort();
        v
    };
    reply.subgroup_parents = sorted(parents);
    reply.archive_bound = sorted(bound);
    let mut hiding: Vec<usize> = hiding.into_iter().collect();
    hiding.sort_unstable();
    reply.hiding_sections = hiding;
    reply
}

#[cfg(test)]
#[path = "sidebar_drag_look_tests.rs"]
mod tests;
