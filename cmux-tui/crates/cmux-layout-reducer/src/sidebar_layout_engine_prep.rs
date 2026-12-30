//! Pre-layout section normalization (`+OneRowPerWorkspace`, `+ArchiveSection`) for
//! [`super::sidebar_layout_engine`].

use crate::sidebar_layout_engine::{
    DOC_PINNED_SECTION, GroupItem, Member, Node, Section, SectionId, Workspace,
};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet};
use std::hash::{BuildHasherDefault, Hasher};

#[derive(Default)]
struct FnvHasher(u64);

impl Hasher for FnvHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        let mut h = if self.0 == 0 { 0xcbf2_9ce4_8422_2325 } else { self.0 };
        for &b in bytes {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
        self.0 = h;
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }
}

type FastHashSet<T> = HashSet<T, BuildHasherDefault<FnvHasher>>;

/// `listingEachWorkspaceOnce`: each workspace id listed once, by the first section that lists it.
pub(crate) fn listing_each_workspace_once(sections: &[Section]) -> Cow<'_, [Section]> {
    let est: usize = sections
        .iter()
        .map(|s| {
            s.nodes
                .iter()
                .map(|n| match n {
                    Node::Group(g) => g.workspaces.len(),
                    Node::Workspace(_) => 1,
                    Node::Item(_) => 0,
                })
                .sum::<usize>()
        })
        .sum();
    let mut seen: FastHashSet<&str> =
        HashSet::with_capacity_and_hasher(est, BuildHasherDefault::default());
    let mut repeated: FastHashSet<&str> = HashSet::default();
    for section in sections {
        for ws in section.nodes.iter().flat_map(Node::workspaces) {
            if !seen.insert(&ws.id) {
                repeated.insert(&ws.id);
            }
        }
    }
    if repeated.is_empty() {
        return Cow::Borrowed(sections);
    }
    let mut owner: HashMap<&str, SectionId> = HashMap::with_capacity(repeated.len());
    for section in sections {
        for ws in section.nodes.iter().flat_map(Node::workspaces) {
            if repeated.contains(ws.id.as_str()) && !owner.contains_key(ws.id.as_str()) {
                owner.insert(&ws.id, section.id());
            }
        }
    }
    sections
        .iter()
        .map(|section| {
            let id = section.id();
            let mut kept: HashSet<String> = HashSet::new();
            let mut keeps = |ws: &Workspace| match owner.get(ws.id.as_str()) {
                None => true,
                Some(stays) => *stays == id && kept.insert(ws.id.clone()),
            };
            let nodes = section
                .nodes
                .iter()
                .filter_map(|node| match node {
                    Node::Workspace(ws) => keeps(ws).then(|| node.clone()),
                    Node::Group(group) => {
                        let mut g = group.clone();
                        let (mut workspaces, mut items) = (Vec::new(), Vec::new());
                        for member in group.members() {
                            match member {
                                Member::Workspace(ws) => {
                                    if keeps(ws) {
                                        workspaces.push(ws.clone());
                                    }
                                }
                                Member::Item(item) => items.push(GroupItem {
                                    item: item.clone(),
                                    after: workspaces.last().map(|w: &Workspace| w.id.clone()),
                                }),
                            }
                        }
                        (g.workspaces, g.items) = (workspaces, items);
                        Some(Node::Group(g))
                    }
                    Node::Item(_) => Some(node.clone()),
                })
                .collect();
            Section { nodes, ..section.clone_without_nodes() }
        })
        .collect::<Vec<_>>()
        .into()
}

/// `withoutArchived`: the sections without their archived rows and groups; `active` keeps its place.
pub(crate) fn without_archived<'a>(
    sections: Cow<'a, [Section]>,
    active: Option<&str>,
) -> Cow<'a, [Section]> {
    let any_archived = sections.iter().any(|section| {
        section.id() != SectionId::Pinned
            && section.doc_id() != Some(DOC_PINNED_SECTION)
            && section.nodes.iter().any(|node| match node {
                Node::Workspace(ws) => ws.archived,
                Node::Item(item) => item.archived,
                Node::Group(g) => {
                    g.is_archived
                        || g.workspaces.iter().any(|w| w.archived)
                        || g.items.iter().any(|i| i.item.archived)
                }
            })
    });
    if !any_archived {
        return sections;
    }
    Cow::Owned(
        sections
            .into_owned()
            .into_iter()
            .map(|section| {
                if section.id() == SectionId::Pinned || section.doc_id() == Some(DOC_PINNED_SECTION)
                {
                    return section;
                }
                let (mut holds_active, mut holds_live, mut holds_rows) =
                    (HashSet::<String>::new(), HashSet::<String>::new(), HashSet::<String>::new());
                for node in section.nodes.iter().rev() {
                    let Node::Group(g) = node else { continue };
                    let id = &g.id;
                    if let Some(active) = active
                        && g.workspaces.iter().any(|w| w.id == active)
                    {
                        holds_active.insert(id.clone());
                    }
                    if !g.workspaces.is_empty() || !g.items.is_empty() {
                        holds_rows.insert(id.clone());
                    }
                    if g.workspaces.iter().any(|w| !w.archived)
                        || g.items.iter().any(|i| !i.item.archived)
                    {
                        holds_live.insert(id.clone());
                    }
                    if g.is_archived {
                        holds_live.remove(id);
                    }
                    let Some(parent) = &g.parent else { continue };
                    if holds_active.contains(id) {
                        holds_active.insert(parent.clone());
                    }
                    if holds_rows.contains(id) {
                        holds_rows.insert(parent.clone());
                    }
                    if holds_live.contains(id) {
                        holds_live.insert(parent.clone());
                    }
                }
                let mut kept: HashSet<String> = HashSet::new();
                let mut live = section.clone_without_nodes();
                for node in section.nodes {
                    match node {
                        Node::Workspace(ws) => {
                            if !ws.archived || Some(ws.id.as_str()) == active {
                                live.nodes.push(Node::Workspace(ws));
                            }
                        }
                        Node::Item(item) => {
                            if !item.archived {
                                live.nodes.push(Node::Item(item));
                            }
                        }
                        Node::Group(mut g) => {
                            let parent_kept = g.parent.as_ref().is_none_or(|p| kept.contains(p));
                            let stays = holds_active.contains(&g.id)
                                || (parent_kept
                                    && !g.is_archived
                                    && (holds_live.contains(&g.id) || !holds_rows.contains(&g.id)));
                            if !stays {
                                continue;
                            }
                            kept.insert(g.id.clone());
                            g.workspaces.retain(|w| !w.archived || Some(w.id.as_str()) == active);
                            g.items.retain(|i| !i.item.archived);
                            live.nodes.push(Node::Group(g));
                        }
                    }
                }
                live
            })
            .collect(),
    )
}
