//! A loose workspace row's insert and removal, spliced into the layout shown (`SidebarLayout+Insert.swift`): part of
//! `sidebar_layout_fold`, in its own file. Each rule comes in two forms: by the whole section (`insert_loose`,
//! `remove_loose`: the JSON op), and by only what the rule reads of the section (`insert_loose_between`,
//! `remove_loose_from`: the layout handle, `sidebar_layout_state`, where a change crosses with its own rows). The
//! first is the second with the section's nodes looked up, so there is one copy of each rule.

use super::*;

/// `SidebarRowInsertion`: a set that added a loose row (its section as the set left it, the row's node index).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Insertion {
    pub section: Section,
    pub node: usize,
    #[serde(default)]
    pub workspace: Option<Workspace>,
}

/// `SidebarRowRemoval`: a set that took a loose row out (its section after the removal, the row's node index).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Removal {
    pub section: Section,
    pub node: usize,
    pub workspace: Workspace,
}

fn splices_loose(l: &IndexedLayout, o: &Options) -> bool {
    workspaces_only(o)
        && l.layout.gap_y.is_none()
        && o.session_tree.is_none()
        && o.row_limit == 0
        && l.layout.pinned_chats_y.is_none()
        && l.layout.earlier_chats_y.is_none()
}

/// What a loose-row splice reads of the row's section: its id and kind and how many nodes it lists, never the nodes.
#[derive(Debug, Clone, PartialEq)]
pub struct Shell {
    pub id: SectionId,
    /// A computer's section.
    pub machine: bool,
    /// A document section (`isDocSection`).
    pub doc: bool,
    /// The section's nodes, as the set left them.
    pub nodes: usize,
}

impl Shell {
    pub fn of(section: &Section) -> Shell {
        Shell {
            id: section.id(),
            machine: section.machine().is_some(),
            doc: is_doc_section(section),
            nodes: section.nodes.len(),
        }
    }
}

/// The first node after `k` that a batch does not splice in later (`pending`): the node whose row the new row goes
/// before.
pub fn later_node(k: usize, pending: &HashSet<usize>) -> usize {
    let mut after = k + 1;
    while pending.contains(&after) {
        after += 1;
    }
    after
}

/// `insertLoose`: `insertion`'s workspace row spliced in as `make` lays it out with the row added; the rows after it
/// move down by its slot and the section's later rows count one more node before them. False (unchanged) when the
/// row cannot be spliced. `pending`: later nodes a batch splices in after this one (no row has them yet).
pub fn insert_loose(
    l: &mut IndexedLayout,
    insertion: &Insertion,
    base: &Metrics,
    o: &Options,
    pending: &HashSet<usize>,
) -> bool {
    let Some(ws) = &insertion.workspace else { return false };
    let nodes = &insertion.section.nodes;
    let k = insertion.node;
    let next = nodes.get(later_node(k, pending));
    let previous = k.checked_sub(1).and_then(|p| nodes.get(p));
    insert_loose_between(l, &Shell::of(&insertion.section), ws, next, previous, base, o).is_some()
}

/// [`insert_loose`] by the two nodes it reads of the section: `next`, the first node after the new one that a batch
/// does not splice in later, and `previous`, the node right before it. Answers what it changed; nil (unchanged) when
/// the row cannot be spliced.
pub fn insert_loose_between(
    l: &mut IndexedLayout,
    section: &Shell,
    ws: &Workspace,
    next: Option<&Node>,
    previous: Option<&Node>,
    base: &Metrics,
    o: &Options,
) -> Option<Spliced> {
    if !splices_loose(l, o)
        || o.excluded_workspaces.contains(&ws.id)
        || !section.machine
        || section.doc
        || folds(ws, o)
        || l.position(&Key::Workspace(ws.id.clone())).is_some()
    {
        return None;
    }
    // Where `make` puts the node: right before the row of the node after it, or right after the row of the loose
    // node before it, each its node's own top-level row drawn in node order.
    let section_id = section.id.clone();
    let own_row = |node: &Node| {
        if folds_node(node, o) {
            return None;
        }
        let at = l.position(&row_key(node))?;
        l.row_at(at).filter(|r| is_own_top_row(r, &section_id)).map(|r| (at, r))
    };
    let placed = if let Some((next, row)) = next.and_then(own_row) {
        Some((next, row.y, row.sibling_index))
    } else if let Some((previous, row)) = previous.filter(|n| is_loose(n)).and_then(own_row) {
        Some((previous + 1, max_y(row) + l.layout.row_spacing, row.sibling_index + 1))
    } else {
        None
    };
    let (at, y, sibling) = placed?;
    let m = base.resolved(o);
    if m.row_spacing != l.layout.row_spacing {
        return None;
    }
    let mut row = Row::new(Key::Workspace(ws.id.clone()), y, ws.height, section_id.clone());
    row.sibling_index = sibling;
    row.content = Some(Content::base(ws));
    let slot = ws.height + m.row_spacing;
    l.replace_rows(at..at, vec![row], slot);
    // The section's later rows: a top-level row's node index, and a member's group index, count the new node.
    let mut renumbered = 0;
    for later in l.layout.rows.iter_mut().skip(at + 1) {
        if later.section != section_id {
            break;
        }
        renumbered += 1;
        if !matches!(later.key, Key::DoneFold(_) | Key::ShowMore(_))
            && later.parent_index.is_none()
            && later.sibling_index >= sibling
        {
            later.sibling_index += 1;
        }
        if let Some(parent) = later.parent_index
            && parent >= sibling
        {
            later.parent_index = Some(parent + 1);
        }
    }
    // The section's header counts its nodes.
    let header = l.position(&Key::Section(section_id));
    if let Some(row) = header.and_then(|h| l.row_at_mut(h)) {
        row.child_count += 1;
    }
    Some(Spliced { at, removed: 0, inserted: 1, dy: slot, renumbered, header })
}

/// `removeLoose`: `removal`'s workspace row taken out as `make` lays out the sections without it; the rows after it
/// move up by its slot and the section's later rows count one node fewer. False (unchanged) when it cannot be.
pub fn remove_loose(l: &mut IndexedLayout, removal: &Removal, base: &Metrics, o: &Options) -> bool {
    remove_loose_from(l, &Shell::of(&removal.section), removal.node, &removal.workspace, base, o)
        .is_some()
}

/// [`remove_loose`] by what it reads of the section (`section`, as the removal left it) and the row's node index
/// `k`. Answers what it changed; nil (unchanged) when the row cannot be taken out.
pub fn remove_loose_from(
    l: &mut IndexedLayout,
    section: &Shell,
    k: usize,
    ws: &Workspace,
    base: &Metrics,
    o: &Options,
) -> Option<Spliced> {
    let section_id = section.id.clone();
    if !splices_loose(l, o) || !section.machine || section.doc || section.nodes == 0 || folds(ws, o)
    {
        return None;
    }
    let at = l.position(&Key::Workspace(ws.id.clone()))?;
    let row = l.row_at(at).cloned()?;
    if !is_own_top_row(&row, &section_id)
        || row.sibling_index != k
        || base.resolved(o).row_spacing != l.layout.row_spacing
    {
        return None;
    }
    let spacing = l.layout.row_spacing;
    // The row's slot is its height and the spacing to a row of its section beside it.
    let slot = row.height + spacing;
    let next_follows = l
        .row_at(at + 1)
        .is_some_and(|n| n.section == section_id && (n.y - (max_y(&row) + spacing)).abs() < 0.001);
    let previous = at.checked_sub(1).and_then(|p| l.row_at(p));
    let follows_previous = previous
        .is_some_and(|p| p.section == section_id && (row.y - (max_y(p) + spacing)).abs() < 0.001);
    // Another row of the section stays: a section left with only its header draws `make`'s empty placeholder.
    let previous_is_header = previous.is_some_and(|p| p.key == Key::Section(section_id.clone()));
    if !(next_follows || (follows_previous && !previous_is_header)) {
        return None;
    }
    l.replace_rows(at..at + 1, Vec::new(), -slot);
    let mut renumbered = 0;
    for later in l.layout.rows.iter_mut().skip(at) {
        if later.section != section_id {
            break;
        }
        renumbered += 1;
        if !matches!(later.key, Key::DoneFold(_) | Key::ShowMore(_))
            && later.parent_index.is_none()
            && later.sibling_index > k
        {
            later.sibling_index -= 1;
        }
        if let Some(parent) = later.parent_index
            && parent > k
        {
            later.parent_index = Some(parent - 1);
        }
    }
    let header = l.position(&Key::Section(section_id));
    if let Some(row) = header.and_then(|h| l.row_at_mut(h)) {
        row.child_count = row.child_count.saturating_sub(1);
    }
    Some(Spliced { at, removed: 1, inserted: 0, dy: -slot, renumbered, header })
}

/// Whether `ws` is drawn behind a fold row (Done, Settled, Automatic, archived), out of node order.
fn folds(ws: &Workspace, o: &Options) -> bool {
    ws.archived || (o.folds_done && ws.done) || o.settles(ws) || o.automates(ws)
}

fn folds_node(node: &Node, o: &Options) -> bool {
    match node {
        Node::Workspace(ws) => folds(ws, o),
        Node::Item(item) => item.archived,
        Node::Group(_) => false,
    }
}

fn is_loose(node: &Node) -> bool {
    !matches!(node, Node::Group(_))
}

/// The row key `make` gives a node's own row.
fn row_key(node: &Node) -> Key {
    match node {
        Node::Workspace(ws) => Key::Workspace(ws.id.clone()),
        Node::Group(group) => Key::Group(group.id.clone()),
        Node::Item(item) => Key::Item(item.id.clone()),
    }
}

/// `row` is a top-level row of `section` drawn for its own node, not a member.
fn is_own_top_row(row: &Row, section: &SectionId) -> bool {
    row.section == *section && row.parent_index.is_none() && row.depth == 0 && !row.stands_for_group
}
