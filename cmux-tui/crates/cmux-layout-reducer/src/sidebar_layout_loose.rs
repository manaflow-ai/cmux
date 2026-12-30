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

fn splices_loose(l: &IndexedLayout, o: &Options, keycaps: Option<bool>) -> bool {
    workspaces_only(o)
        && l.layout.gap_y.is_none()
        && splices_under_tree(o, keycaps)
        && o.row_limit == 0
        && l.layout.pinned_chats_y.is_none()
        && l.layout.earlier_chats_y.is_none()
}

/// `splicesUnderTree`: whether a one-row splice can stand for the full layout under the session tree `o` draws
/// (none: always). Not with the tree's keycaps or chat history, which a new row renumbers or moves. The options do
/// not carry the keycaps, so the caller says whether they are shown (`keycaps`); a caller that does not say is
/// refused under a tree, never guessed.
fn splices_under_tree(o: &Options, keycaps: Option<bool>) -> bool {
    o.session_tree.is_none() || (keycaps == Some(false) && o.chat_history.is_none())
}

/// Under a session tree, whether no listed session started `id` and it started none: its row then has no depth,
/// chevron or roll-up, and no other row's changes. The scan is of the lineage, not the rows.
fn is_lone_root(o: &Options, id: &str) -> bool {
    o.session_tree.as_ref().is_none_or(|tree| {
        !tree.parents.contains_key(id) && !tree.parents.values().any(|p| p == id)
    })
}

/// `isTreeRoot`: `row` draws at the session tree's top level (always, without a tree): no sub-session's row.
fn is_tree_root(row: &Row) -> bool {
    row.content.as_ref().is_none_or(|c| c.tree_depth == 0)
}

/// `renumberEarlierRows`: the session tree draws a sub-session right under its parent, so a row above the spliced
/// one can be a later node's. The rows of `section` before `at` whose node index is `first` or more count one node
/// more (`grows`) or fewer, as the rows after it do. The positions of the rows it changed, top first.
fn renumber_earlier_rows(
    l: &mut IndexedLayout,
    at: usize,
    section: &SectionId,
    first: usize,
    grows: bool,
) -> Vec<usize> {
    let step = |n: usize| if grows { n.saturating_add(1) } else { n.saturating_sub(1) };
    let mut changed = Vec::new();
    for (i, earlier) in l.layout.rows.iter_mut().enumerate().take(at).rev() {
        if earlier.section != *section {
            break;
        }
        let mut moved = false;
        // A header and a fold row are no node's.
        if !matches!(earlier.key, Key::Section(_) | Key::DoneFold(_) | Key::ShowMore(_))
            && earlier.parent_index.is_none()
            && earlier.sibling_index >= first
        {
            earlier.sibling_index = step(earlier.sibling_index);
            moved = true;
        }
        if let Some(parent) = earlier.parent_index
            && parent >= first
        {
            earlier.parent_index = Some(step(parent));
            moved = true;
        }
        if moved {
            changed.push(i);
        }
    }
    changed.reverse();
    changed
}

/// What a splice changed of the rows, for a caller that holds its own copy of them and follows by the change alone
/// (`sidebar_layout_state`): `removed` rows at `at` replaced with `inserted` rows, every row after them moved by
/// `dy`; the `renumbered` rows right after the inserted ones had their node indices looked at; `header` is the row
/// whose count or fold flag the splice set.
#[derive(Debug, Clone, PartialEq)]
pub struct Spliced {
    pub at: usize,
    pub removed: usize,
    pub inserted: usize,
    pub dy: f64,
    pub renumbered: usize,
    pub header: Option<usize>,
    /// Rows before `at` whose node indices changed too (under the session tree a later node's row can draw above).
    pub earlier: Vec<usize>,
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
    let mut after = k.saturating_add(1);
    while pending.contains(&after) {
        after = after.saturating_add(1);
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
    insert(l, insertion, base, o, pending, None).is_some()
}

/// [`insert_loose`], saying whether the session tree's keycaps are shown (`keycaps`) and answering what it changed.
pub(super) fn insert(
    l: &mut IndexedLayout,
    insertion: &Insertion,
    base: &Metrics,
    o: &Options,
    pending: &HashSet<usize>,
    keycaps: Option<bool>,
) -> Option<Spliced> {
    let ws = insertion.workspace.as_ref()?;
    let nodes = &insertion.section.nodes;
    let k = insertion.node;
    let next = nodes.get(later_node(k, pending));
    let previous = k.checked_sub(1).and_then(|p| nodes.get(p));
    let shell = Shell::of(&insertion.section);
    insert_loose_between(l, &shell, k, ws, next, previous, base, o, keycaps)
}

/// [`insert_loose`] by the two nodes it reads of the section: `next`, the first node after the new one that a batch
/// does not splice in later, and `previous`, the node right before it. Answers what it changed; nil (unchanged) when
/// the row cannot be spliced.
///
/// Under the session tree (`keycaps`: whether its keycaps are shown) the rows draw in lineage order, not node order:
/// a root draws after every earlier root's subtree. Only a root no session started and that started none is
/// spliced: it stands right before the next node's row when that one is a root too, or (as the section's last node,
/// `k`) right after the root before it when that one draws nothing under it.
#[allow(
    clippy::too_many_arguments,
    reason = "the rule's inputs, each read; a struct would only rename them"
)]
pub fn insert_loose_between(
    l: &mut IndexedLayout,
    section: &Shell,
    k: usize,
    ws: &Workspace,
    next: Option<&Node>,
    previous: Option<&Node>,
    base: &Metrics,
    o: &Options,
    keycaps: Option<bool>,
) -> Option<Spliced> {
    if !splices_loose(l, o, keycaps)
        || !is_lone_root(o, &ws.id)
        || o.excluded_workspaces.contains(&ws.id)
        || !section.machine
        || section.doc
        || folds(ws, o)
        || l.position(&Key::Workspace(ws.id.clone())).is_some()
    {
        return None;
    }
    let nests = o.session_tree.is_some();
    // Where `make` puts the node: right before the row of the node after it, or right after the row of the loose
    // node before it, each its node's own top-level row drawn in node order.
    let section_id = section.id.clone();
    let own_row = |node: &Node| {
        if folds_node(node, o) {
            return None;
        }
        let at = l.position(&row_key(node))?;
        let own = |r: &&Row| is_own_top_row(r, &section_id) && (!nests || is_tree_root(r));
        l.row_at(at).filter(own).map(|r| (at, r))
    };
    // Under the tree, after the root before it only as the last node, and only when nothing draws under that root.
    let ends = |previous: usize| {
        !nests
            || (k.saturating_add(1) == section.nodes
                && l.row_at(previous.saturating_add(1)).is_none_or(is_tree_root))
    };
    let placed = if let Some((next, row)) = next.and_then(own_row) {
        Some((next, row.y, row.sibling_index))
    } else if let Some((previous, row)) =
        previous.filter(|n| is_loose(n)).and_then(own_row).filter(|(previous, _)| ends(*previous))
    {
        Some((
            previous.saturating_add(1),
            max_y(row) + l.layout.row_spacing,
            row.sibling_index.saturating_add(1),
        ))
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
    let mut renumbered: usize = 0;
    for later in l.layout.rows.iter_mut().skip(at.saturating_add(1)) {
        if later.section != section_id {
            break;
        }
        renumbered = renumbered.saturating_add(1);
        if !matches!(later.key, Key::DoneFold(_) | Key::ShowMore(_))
            && later.parent_index.is_none()
            && later.sibling_index >= sibling
        {
            later.sibling_index = later.sibling_index.saturating_add(1);
        }
        if let Some(parent) = later.parent_index
            && parent >= sibling
        {
            later.parent_index = Some(parent.saturating_add(1));
        }
    }
    // Under the tree a later node's row can draw above the new one (a sub-session under an earlier root).
    let earlier =
        if nests { renumber_earlier_rows(l, at, &section_id, sibling, true) } else { Vec::new() };
    // The section's header counts its nodes.
    let header = l.position(&Key::Section(section_id));
    if let Some(row) = header.and_then(|h| l.row_at_mut(h)) {
        row.child_count = row.child_count.saturating_add(1);
    }
    Some(Spliced { at, removed: 0, inserted: 1, dy: slot, renumbered, header, earlier })
}

/// `removeLoose`: `removal`'s workspace row taken out as `make` lays out the sections without it; the rows after it
/// move up by its slot and the section's later rows count one node fewer. False (unchanged) when it cannot be.
pub fn remove_loose(l: &mut IndexedLayout, removal: &Removal, base: &Metrics, o: &Options) -> bool {
    let shell = Shell::of(&removal.section);
    remove_loose_from(l, &shell, removal.node, &removal.workspace, base, o, None).is_some()
}

/// [`remove_loose`] by what it reads of the section (`section`, as the removal left it) and the row's node index
/// `k`. Answers what it changed; nil (unchanged) when the row cannot be taken out. Under the session tree
/// (`keycaps`: whether its keycaps are shown) only a root with no sub-session goes alone: no other row's depth, order
/// or roll-up reads it.
pub fn remove_loose_from(
    l: &mut IndexedLayout,
    section: &Shell,
    k: usize,
    ws: &Workspace,
    base: &Metrics,
    o: &Options,
    keycaps: Option<bool>,
) -> Option<Spliced> {
    let section_id = section.id.clone();
    if !splices_loose(l, o, keycaps)
        || !section.machine
        || section.doc
        || section.nodes == 0
        || folds(ws, o)
    {
        return None;
    }
    let nests = o.session_tree.is_some();
    let at = l.position(&Key::Workspace(ws.id.clone()))?;
    let row = l.row_at(at).cloned()?;
    if !is_own_top_row(&row, &section_id)
        || row.sibling_index != k
        || (nests
            && !(is_tree_root(&row) && row.content.as_ref().is_none_or(|c| c.tree_fold.is_none())))
        || base.resolved(o).row_spacing != l.layout.row_spacing
    {
        return None;
    }
    let spacing = l.layout.row_spacing;
    // The row's slot is its height and the spacing to a row of its section beside it.
    let slot = row.height + spacing;
    let next_follows = l
        .row_at(at.saturating_add(1))
        .is_some_and(|n| n.section == section_id && (n.y - (max_y(&row) + spacing)).abs() < 0.001);
    let previous = at.checked_sub(1).and_then(|p| l.row_at(p));
    let follows_previous = previous
        .is_some_and(|p| p.section == section_id && (row.y - (max_y(p) + spacing)).abs() < 0.001);
    // Another row of the section stays: a section left with only its header draws `make`'s empty placeholder.
    let previous_is_header = previous.is_some_and(|p| p.key == Key::Section(section_id.clone()));
    if !(next_follows || (follows_previous && !previous_is_header)) {
        return None;
    }
    l.replace_rows(at..at.saturating_add(1), Vec::new(), -slot);
    let mut renumbered: usize = 0;
    for later in l.layout.rows.iter_mut().skip(at) {
        if later.section != section_id {
            break;
        }
        renumbered = renumbered.saturating_add(1);
        if !matches!(later.key, Key::DoneFold(_) | Key::ShowMore(_))
            && later.parent_index.is_none()
            && later.sibling_index > k
        {
            later.sibling_index = later.sibling_index.saturating_sub(1);
        }
        if let Some(parent) = later.parent_index
            && parent > k
        {
            later.parent_index = Some(parent.saturating_sub(1));
        }
    }
    let earlier = if nests {
        renumber_earlier_rows(l, at, &section_id, k.saturating_add(1), false)
    } else {
        Vec::new()
    };
    let header = l.position(&Key::Section(section_id));
    if let Some(row) = header.and_then(|h| l.row_at_mut(h)) {
        row.child_count = row.child_count.saturating_sub(1);
    }
    Some(Spliced { at, removed: 1, inserted: 0, dy: -slot, renumbered, header, earlier })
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
