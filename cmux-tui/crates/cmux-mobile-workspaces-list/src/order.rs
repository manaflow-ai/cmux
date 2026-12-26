//! One Mac's rows in its sidebar's order, worked out with the Mac's own
//! engine: the sidebar document's view (`sidebar_doc::view`) and its
//! projection into the list's nodes (`sidebar_doc::project`), the same two
//! calls the Mac app's sidebar reads, then each group's sort
//! (`sidebar_doc_listing::ordered`).
//!
//! - **Pinned**: this Mac's workspaces at the top level of the Pinned band,
//!   in document order, as the Mac's Pinned section draws them. A member
//!   pinned inside its group (`extra.pinned`) stays in its group, marked; a
//!   pinned group's members list under their group.
//! - **Pinned groups**: a group of the Pinned band that holds this Mac's live
//!   workspaces lists first among the rows, its members under it, where the
//!   Mac draws it (above its machine section).
//! - **Rows**: the Mac's machine section as the Mac lists it: a loose
//!   workspace, a group header with its workspace members right after it
//!   (in the group's sort), a nested group after its parent's members, as
//!   `project` lists them. Links, tabs and apps are not drawn on the phone.
//!   A group with no live member keeps its place as a header alone.
//! - **Elsewhere**: this Mac's workspaces placed in a custom section follow
//!   the machine section, in document order; the live workspaces the
//!   document does not place yet go right before the archived tail, where
//!   the Mac's view puts them (and where adopting them puts them).
//! - With no document (an older Mac): the live order as the app gave it.
//!
//! Folding is the phone's own: every group is read open and the phone's
//! folds hide members here, so a group's member count is the same folded
//! or not.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use cmux_layout_reducer::sidebar_doc::project::{self, Node};
use cmux_layout_reducer::sidebar_doc::view::{self, LiveWorkspace, ViewRequest, WindowFilter};
use cmux_layout_reducer::sidebar_doc::{
    Body, Doc, GroupSort, Item, PINNED_SECTION_ID, machine_section_id,
};
use cmux_layout_reducer::sidebar_doc_listing::{self, Sort, SortMember};

/// A live workspace of one Mac, as the order reads it.
#[derive(Debug, Clone, PartialEq)]
pub struct LiveRow {
    /// The daemon key (the app's `Workspace.id`).
    pub id: Arc<str>,
    /// The workspace's resource id: what the sidebar document refers to it by.
    pub resource: Option<Arc<str>>,
    pub title: Arc<str>,
    /// Latest activity, seconds since 1970 (a Recent sort).
    pub last_activity: Option<f64>,
}

/// One entry of a Mac's order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Entry {
    Workspace {
        id: Arc<str>,
        depth: u8,
        /// Under a group folded on this phone (itself or an ancestor).
        hidden: bool,
        /// The entry index of the group header it is listed under.
        group: Option<usize>,
    },
    Group {
        item: Arc<str>,
        name: Arc<str>,
        depth: u8,
        folded: bool,
        /// Under a group folded on this phone.
        hidden: bool,
        /// The entry index of its parent group's header.
        parent: Option<usize>,
    },
}

/// A Mac's order: its pinned workspaces and its rows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MacOrder {
    pub pinned: Vec<Arc<str>>,
    pub rows: Vec<Entry>,
    /// A group in this Mac's document sorts by name or recency: a title or
    /// an activity change can move a row.
    pub sorts_by_value: bool,
}

/// The phone's folds of one Mac: group item id -> folded.
pub type Folds = HashMap<String, bool>;

#[inline]
fn compare_digit_runs(ab: &[u8], i: &mut usize, bb: &[u8], j: &mut usize) -> std::cmp::Ordering {
    let i_start = *i;
    *i += 1;
    while ab.get(*i).is_some_and(u8::is_ascii_digit) {
        *i += 1;
    }
    let j_start = *j;
    *j += 1;
    while bb.get(*j).is_some_and(u8::is_ascii_digit) {
        *j += 1;
    }
    let mut li = i_start;
    while li < *i && ab.get(li) == Some(&b'0') {
        li += 1;
    }
    let mut rj = j_start;
    while rj < *j && bb.get(rj) == Some(&b'0') {
        rj += 1;
    }
    let l = ab.get(li..*i).unwrap_or_default();
    let r = bb.get(rj..*j).unwrap_or_default();
    l.len().cmp(&r.len()).then_with(|| l.cmp(r))
}

#[cold]
fn natural_cmp_unicode(
    full_a: &str,
    full_b: &str,
    mut i: usize,
    mut j: usize,
) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let (ab, bb) = (full_a.as_bytes(), full_b.as_bytes());
    loop {
        match (ab.get(i).copied(), bb.get(j).copied()) {
            (None, None) => return full_a.cmp(full_b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(cb), Some(db)) if cb.is_ascii_digit() && db.is_ascii_digit() => {
                let by_value = compare_digit_runs(ab, &mut i, bb, &mut j);
                if by_value != Ordering::Equal {
                    return by_value;
                }
            }
            (Some(cb), Some(db)) if cb < 0x80 && db < 0x80 => {
                let by_char = cb.to_ascii_lowercase().cmp(&db.to_ascii_lowercase());
                if by_char != Ordering::Equal {
                    return by_char;
                }
                i += 1;
                j += 1;
            }
            _ => {
                let Some(c) = full_a.get(i..).and_then(|tail| tail.chars().next()) else {
                    return Ordering::Less;
                };
                let Some(d) = full_b.get(j..).and_then(|tail| tail.chars().next()) else {
                    return Ordering::Greater;
                };
                let by_char = c.to_lowercase().cmp(d.to_lowercase());
                if by_char != Ordering::Equal {
                    return by_char;
                }
                i += c.len_utf8();
                j += d.len_utf8();
            }
        }
    }
}

/// Finder-like order of two titles: case-insensitive, digit runs by value.
pub fn natural_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    if std::ptr::eq(a.as_ptr(), b.as_ptr()) && a.len() == b.len() {
        return Ordering::Equal;
    }
    let (ab, bb) = (a.as_bytes(), b.as_bytes());
    let (mut i, mut j) = (0usize, 0usize);
    loop {
        match (ab.get(i).copied(), bb.get(j).copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(cb), Some(db)) if cb.is_ascii_digit() && db.is_ascii_digit() => {
                let by_value = compare_digit_runs(ab, &mut i, bb, &mut j);
                if by_value != Ordering::Equal {
                    return by_value;
                }
            }
            (Some(cb), Some(db)) if cb < 0x80 && db < 0x80 => {
                let by_char = cb.to_ascii_lowercase().cmp(&db.to_ascii_lowercase());
                if by_char != Ordering::Equal {
                    return by_char;
                }
                i += 1;
                j += 1;
            }
            _ => return natural_cmp_unicode(a, b, i, j),
        }
    }
}

/// Whether a view row is a tile of the Pinned section: a workspace at the top level of the Pinned
/// band. Pins inside a group (`extra.pinned`) and a pinned group's members are not.
fn is_pinned(row: &view::Row) -> bool {
    row.section == PINNED_SECTION_ID && row.parent.is_none()
}

/// One Mac's view of the Pinned band's groups.
struct Band<'d, 'a> {
    doc: &'d Doc,
    session: &'d str,
    by_resource: &'d HashMap<&'a str, &'a LiveRow>,
    folds: &'d Folds,
}

impl<'a> Band<'_, 'a> {
    /// The live workspace of this Mac that `item` places.
    fn member(&self, item: &Item) -> Option<&'a LiveRow> {
        let reference = item.body.workspace()?;
        if reference.session_id != self.session {
            return None;
        }
        self.by_resource.get(reference.workspace_id.as_str()).copied()
    }

    /// Whether `group`'s subtree holds one of this Mac's live workspaces not listed yet.
    fn holds(&self, group: &Item, listed: &HashSet<&'a str>, level: usize) -> bool {
        level <= MAX_DEPTH
            && self.doc.list(PINNED_SECTION_ID, Some(group.id.as_str())).any(|child| {
                if child.body.is_group() {
                    self.holds(child, listed, level + 1)
                } else {
                    self.member(child).is_some_and(|live| !listed.contains(live.id.as_ref()))
                }
            })
    }

    /// `group`'s header, its members in its sort, then its nested groups, as a machine section's.
    #[allow(clippy::too_many_arguments)]
    fn group(
        &self,
        group: &Item,
        depth: u8,
        parent: Option<usize>,
        hidden: bool,
        listed: &mut HashSet<&'a str>,
        out: &mut MacOrder,
        level: usize,
    ) {
        let Body::Group { name, collapsed, .. } = &group.body else { return };
        if level > MAX_DEPTH {
            return;
        }
        let folded = self.folds.get(&group.id).copied().unwrap_or(*collapsed);
        let at = out.rows.len();
        out.rows.push(Entry::Group {
            item: Arc::from(group.id.as_str()),
            name: Arc::from(name.as_str()),
            depth,
            folded,
            hidden,
            parent,
        });
        let children: Vec<&Item> =
            self.doc.list(PINNED_SECTION_ID, Some(group.id.as_str())).collect();
        let mut members: Vec<(&'a LiveRow, SortMember)> = children
            .iter()
            .filter_map(|child| {
                let live = self.member(child)?;
                Some((
                    live,
                    SortMember {
                        pinned: child.pinned_in_group(),
                        archived: child.archived() || group.archived(),
                        name_rank: 0,
                        last_activity: live.last_activity,
                    },
                ))
            })
            .collect();
        let sort = match group.group_sort() {
            GroupSort::Name => Some(Sort::Name),
            GroupSort::Recent => Some(Sort::Recent),
            _ => None,
        };
        if let Some(sort) = sort {
            members = sorted(sort, members);
        }
        for (live, _) in members {
            if listed.insert(live.id.as_ref()) {
                out.rows.push(Entry::Workspace {
                    id: live.id.clone(),
                    depth: depth.saturating_add(1),
                    hidden: hidden || folded,
                    group: Some(at),
                });
            }
        }
        for child in children.into_iter().filter(|child| child.body.is_group()) {
            self.group(
                child,
                depth.saturating_add(1),
                Some(at),
                hidden || folded,
                listed,
                out,
                level + 1,
            );
        }
    }
}

/// Deepest group nesting followed (a cycle is not).
const MAX_DEPTH: usize = 16;

/// `members` in a group's `sort` (`sidebar_doc_listing::ordered`); equal titles share a name rank.
fn sorted(sort: Sort, mut members: Vec<(&LiveRow, SortMember)>) -> Vec<(&LiveRow, SortMember)> {
    if members.len() <= 1 {
        return members;
    }
    if sort == Sort::Name {
        let mut by_name: Vec<usize> = (0..members.len()).collect();
        by_name.sort_by(|&a, &b| {
            let ta = members.get(a).map_or("", |(r, _)| r.title.as_ref());
            let tb = members.get(b).map_or("", |(r, _)| r.title.as_ref());
            natural_cmp(ta, tb)
        });
        let mut rank = 0i64;
        let mut previous: Option<&str> = None;
        for idx in by_name {
            if let Some((row, key)) = members.get_mut(idx) {
                let title = row.title.as_ref();
                if previous.is_some_and(|p| natural_cmp(p, title) != std::cmp::Ordering::Equal) {
                    rank += 1;
                }
                key.name_rank = rank;
                previous = Some(title);
            }
        }
    }
    let keys: Vec<SortMember> = members.iter().map(|(_, key)| key.clone()).collect();
    let order = sidebar_doc_listing::ordered(sort, &keys);
    order.into_iter().filter_map(|i| members.get(i).cloned()).collect()
}

/// `session`'s order in `doc` over its live rows (in the app's live order).
pub fn mac_order<'a>(
    session: &str,
    doc: Option<&Doc>,
    live: &'a [LiveRow],
    folds: &Folds,
) -> MacOrder {
    let Some(doc) = doc else {
        let rows = live
            .iter()
            .map(|row| Entry::Workspace {
                id: row.id.clone(),
                depth: 0,
                hidden: false,
                group: None,
            })
            .collect();
        return MacOrder { pinned: Vec::new(), rows, sorts_by_value: false };
    };
    let by_resource: HashMap<&'a str, &'a LiveRow> =
        live.iter().filter_map(|row| row.resource.as_deref().map(|r| (r, row))).collect();
    let request = ViewRequest {
        live: live
            .iter()
            .filter_map(|row| {
                Some(LiveWorkspace {
                    session_id: session.to_owned(),
                    workspace_id: row.resource.as_deref()?.to_owned(),
                    title: Some(row.title.to_string()),
                })
            })
            .collect(),
        // Every section: another machine's list may hold a workspace of this Mac (Elsewhere below).
        window: WindowFilter { room: None, sessions: None },
        filter: None,
        // Every group open: the phone folds its own.
        collapsed: Some(Vec::new()),
    };
    let rows = view::view(doc, &request);
    let projection = project::project(doc, &rows);
    let machine = machine_section_id(session);
    let mut listed: HashSet<&'a str> = HashSet::new();
    let mut out = MacOrder::default();

    // Pinned: this Mac's live pinned workspaces, in display order.
    for row in rows.iter().filter(|row| !row.dimmed) {
        let Some(reference) = &row.reference else { continue };
        if reference.session_id != session || !is_pinned(row) {
            continue;
        }
        if let Some(live) = by_resource.get(reference.workspace_id.as_str())
            && listed.insert(live.id.as_ref())
        {
            out.pinned.push(live.id.clone());
        }
    }

    let archived: HashSet<&str> = projection.archived.iter().map(String::as_str).collect();
    let pinned_in_group: HashSet<&str> =
        projection.pinned_in_group.iter().map(String::as_str).collect();
    let sorts: BTreeMap<&str, Sort> = projection
        .group_sorts
        .iter()
        .filter_map(|(group, sort)| {
            let sort = match sort.as_str() {
                "name" => Sort::Name,
                "recent" => Sort::Recent,
                _ => return None,
            };
            Some((group.as_str(), sort))
        })
        .collect();
    out.sorts_by_value = !sorts.is_empty();
    let unplaced: Vec<&'a LiveRow> = projection
        .unplaced
        .iter()
        .filter(|reference| reference.session_id == session)
        .filter_map(|reference| by_resource.get(reference.workspace_id.as_str()).copied())
        .collect();
    let mut unplaced_done = unplaced.is_empty();
    let push_unplaced = |out: &mut MacOrder, listed: &mut HashSet<&'a str>| {
        for live in &unplaced {
            if listed.insert(live.id.as_ref()) {
                out.rows.push(Entry::Workspace {
                    id: live.id.clone(),
                    depth: 0,
                    hidden: false,
                    group: None,
                });
            }
        }
    };

    // Rows: the machine section's nodes as the Mac lists them.
    let nodes = projection.machines.get(session).map(Vec::as_slice).unwrap_or_default();
    // Group item -> its header's entry index and whether its members are hidden.
    let mut headers: HashMap<&str, (usize, bool)> = HashMap::new();
    // The Pinned band's groups that hold this Mac's live workspaces, above its section.
    for top in doc.list(PINNED_SECTION_ID, None).filter(|item| item.body.is_group()) {
        let band = Band { doc, session, by_resource: &by_resource, folds };
        if band.holds(top, &listed, 0) {
            band.group(top, 0, None, false, &mut listed, &mut out, 0);
        }
    }
    for node in nodes {
        match node {
            Node::Workspace { reference, item } => {
                if !unplaced_done && archived.contains(item.as_str()) {
                    push_unplaced(&mut out, &mut listed);
                    unplaced_done = true;
                }
                let Some(live) = by_resource.get(reference.workspace_id.as_str()) else { continue };
                if listed.insert(live.id.as_ref()) {
                    out.rows.push(Entry::Workspace {
                        id: live.id.clone(),
                        depth: 0,
                        hidden: false,
                        group: None,
                    });
                }
            }
            Node::Group { group } => {
                if group.section != machine {
                    continue;
                }
                if !unplaced_done && group.depth == 0 && archived.contains(group.id.as_str()) {
                    push_unplaced(&mut out, &mut listed);
                    unplaced_done = true;
                }
                let parent = group.parent.as_deref().and_then(|p| headers.get(p).copied());
                let hidden = parent.is_some_and(|(_, members_hidden)| members_hidden);
                let folded = folds.get(&group.id).copied().unwrap_or(group.collapsed);
                let at = out.rows.len();
                headers.insert(group.id.as_str(), (at, hidden || folded));
                out.rows.push(Entry::Group {
                    item: Arc::from(group.id.as_str()),
                    name: Arc::from(group.name.as_str()),
                    depth: group.depth,
                    folded,
                    hidden,
                    parent: parent.map(|(index, _)| index),
                });
                let mut members: Vec<(&LiveRow, SortMember)> = group
                    .members
                    .iter()
                    .filter_map(|member| {
                        let live = by_resource.get(member.reference.workspace_id.as_str())?;
                        Some((
                            *live,
                            SortMember {
                                pinned: pinned_in_group.contains(member.item.as_str()),
                                archived: archived.contains(member.item.as_str())
                                    || archived.contains(group.id.as_str()),
                                name_rank: 0,
                                last_activity: live.last_activity,
                            },
                        ))
                    })
                    .collect();
                if let Some(&sort) = sorts.get(group.id.as_str()) {
                    members = sorted(sort, members);
                }
                for (live, _) in members {
                    if listed.insert(live.id.as_ref()) {
                        out.rows.push(Entry::Workspace {
                            id: live.id.clone(),
                            depth: group.depth.saturating_add(1),
                            hidden: hidden || folded,
                            group: Some(at),
                        });
                    }
                }
            }
            Node::Link { .. } => {}
        }
    }
    if !unplaced_done {
        push_unplaced(&mut out, &mut listed);
    }
    // Elsewhere: this Mac's workspaces placed in another section, in document order.
    for row in &rows {
        if row.section == machine || row.section == PINNED_SECTION_ID || row.dimmed {
            continue;
        }
        let Some(reference) = &row.reference else { continue };
        if reference.session_id != session {
            continue;
        }
        if let Some(live) = by_resource.get(reference.workspace_id.as_str())
            && listed.insert(live.id.as_ref())
        {
            out.rows.push(Entry::Workspace {
                id: live.id.clone(),
                depth: 0,
                hidden: false,
                group: None,
            });
        }
    }
    // Live rows the document cannot name (no resource id yet): last, in live order.
    for live in live {
        if live.resource.is_none() && listed.insert(live.id.as_ref()) {
            out.rows.push(Entry::Workspace {
                id: live.id.clone(),
                depth: 0,
                hidden: false,
                group: None,
            });
        }
    }
    out
}
