//! Binary split tree (`Node`), `StackPanes`, and `SplitDir` geometry.

use std::collections::BTreeMap;

use crate::{PaneId, SplitId, ViewportColumn};

mod split_around;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SplitDir {
    /// Split into left/right columns.
    Right,
    /// Split into top/bottom rows.
    Down,
}

/// Pane membership for a stack. Construction rejects empty stacks so layout
/// and protocol consumers never need to assume a member exists.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StackPanes(Vec<PaneId>);

impl StackPanes {
    pub fn new(panes: Vec<PaneId>) -> Option<Self> {
        (!panes.is_empty()).then_some(Self(panes))
    }

    pub fn as_slice(&self) -> &[PaneId] {
        &self.0
    }

    pub fn iter_mut(&mut self) -> impl Iterator<Item = &mut PaneId> {
        self.0.iter_mut()
    }

    pub fn retain(&mut self, predicate: impl FnMut(&PaneId) -> bool) {
        self.0.retain(predicate);
    }
}

impl std::ops::Deref for StackPanes {
    type Target = [PaneId];

    fn deref(&self) -> &Self::Target {
        self.as_slice()
    }
}

/// Binary split tree over panes for one screen.
#[derive(Debug, Clone, PartialEq)]
pub enum Node {
    Leaf(PaneId),
    Split {
        id: SplitId,
        dir: SplitDir,
        ratio: f32,
        a: Box<Node>,
        b: Box<Node>,
        /// The divider between `a` and `b` is drawn as hidden. Only the look
        /// changes: the split, its ratio and its panes stay as they are.
        divider_hidden: bool,
    },
    /// Zellij-style stacked panes. `expanded` preserves the selected member
    /// while focus is elsewhere in the split tree.
    Stack {
        panes: StackPanes,
        expanded: PaneId,
    },
}

impl Node {
    pub fn stack(panes: Vec<PaneId>) -> Option<Self> {
        let expanded = *panes.last()?;
        StackPanes::new(panes).map(|panes| Self::Stack { panes, expanded })
    }

    pub fn stack_with_expanded(panes: Vec<PaneId>, expanded: PaneId) -> Option<Self> {
        let panes = StackPanes::new(panes)?;
        panes.contains(&expanded).then_some(Self::Stack { panes, expanded })
    }

    pub fn pane_ids(&self, out: &mut Vec<PaneId>) {
        match self {
            Node::Leaf(id) => out.push(*id),
            Node::Split { a, b, .. } => {
                a.pane_ids(out);
                b.pane_ids(out);
            }
            Node::Stack { panes, .. } => out.extend(panes.iter().copied()),
        }
    }

    pub fn pane_ids_vec(&self) -> Vec<PaneId> {
        let mut panes = Vec::new();
        self.pane_ids(&mut panes);
        panes
    }

    pub fn contains(&self, target: PaneId) -> bool {
        match self {
            Node::Leaf(id) => *id == target,
            Node::Split { a, b, .. } => a.contains(target) || b.contains(target),
            Node::Stack { panes, .. } => panes.contains(&target),
        }
    }

    pub fn contains_stack_pane(&self, target: PaneId) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { a, b, .. } => {
                a.contains_stack_pane(target) || b.contains_stack_pane(target)
            }
            Node::Stack { panes, .. } => panes.contains(&target),
        }
    }

    pub fn expand_stack_pane(&mut self, target: PaneId) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { a, b, .. } => a.expand_stack_pane(target) || b.expand_stack_pane(target),
            Node::Stack { panes, expanded } if panes.contains(&target) && *expanded != target => {
                *expanded = target;
                true
            }
            Node::Stack { .. } => false,
        }
    }

    pub fn stack_expanded_pane(&self) -> Option<PaneId> {
        match self {
            Node::Leaf(_) => None,
            Node::Split { a, b, .. } => a.stack_expanded_pane().or_else(|| b.stack_expanded_pane()),
            Node::Stack { expanded, .. } => Some(*expanded),
        }
    }

    pub fn collect_stack_expansions(&self, expansions: &mut BTreeMap<Vec<PaneId>, PaneId>) {
        match self {
            Node::Leaf(_) => {}
            Node::Split { a, b, .. } => {
                a.collect_stack_expansions(expansions);
                b.collect_stack_expansions(expansions);
            }
            Node::Stack { panes, expanded } => {
                let mut membership = panes.as_slice().to_vec();
                membership.sort_unstable();
                expansions.insert(membership, *expanded);
            }
        }
    }

    pub fn restore_stack_expansions(&mut self, expansions: &BTreeMap<Vec<PaneId>, PaneId>) {
        match self {
            Node::Leaf(_) => {}
            Node::Split { a, b, .. } => {
                a.restore_stack_expansions(expansions);
                b.restore_stack_expansions(expansions);
            }
            Node::Stack { panes, expanded } => {
                let mut membership = panes.as_slice().to_vec();
                membership.sort_unstable();
                if let Some(current) =
                    expansions.get(&membership).copied().filter(|pane| panes.contains(pane))
                {
                    *expanded = current;
                }
            }
        }
    }

    pub fn first_visible_pane(&self) -> PaneId {
        match self {
            Node::Leaf(pane) => *pane,
            Node::Split { a, .. } => a.first_visible_pane(),
            Node::Stack { expanded, .. } => *expanded,
        }
    }

    pub fn contains_split(&self, target: SplitId) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { id, a, b, .. } => {
                *id == target || a.contains_split(target) || b.contains_split(target)
            }
            Node::Stack { .. } => false,
        }
    }

    pub fn swap_leaves(&mut self, first: PaneId, second: PaneId) -> bool {
        if first == second || !self.contains(first) || !self.contains(second) {
            return false;
        }
        self.swap_leaf_ids(first, second);
        true
    }

    pub fn swap_leaf_ids(&mut self, first: PaneId, second: PaneId) {
        match self {
            Node::Leaf(id) if *id == first => *id = second,
            Node::Leaf(id) if *id == second => *id = first,
            Node::Leaf(_) => {}
            Node::Split { a, b, .. } => {
                a.swap_leaf_ids(first, second);
                b.swap_leaf_ids(first, second);
            }
            Node::Stack { panes, expanded } => {
                let first_in_stack = panes.contains(&first);
                let second_in_stack = panes.contains(&second);
                for pane in panes.iter_mut() {
                    if *pane == first {
                        *pane = second;
                    } else if *pane == second {
                        *pane = first;
                    }
                }
                if first_in_stack != second_in_stack {
                    if *expanded == first {
                        *expanded = second;
                    } else if *expanded == second {
                        *expanded = first;
                    }
                }
            }
        }
    }

    pub fn split_leaf(
        &mut self,
        target: PaneId,
        split_id: SplitId,
        dir: SplitDir,
        new_pane: PaneId,
    ) -> bool {
        match self {
            Node::Leaf(id) if *id == target => {
                let old = Node::Leaf(*id);
                *self = Node::Split {
                    id: split_id,
                    dir,
                    ratio: 0.5,
                    a: Box::new(old),
                    b: Box::new(Node::Leaf(new_pane)),
                    divider_hidden: false,
                };
                true
            }
            Node::Leaf(_) => false,
            Node::Split { a, b, .. } => {
                a.split_leaf(target, split_id, dir, new_pane)
                    || b.split_leaf(target, split_id, dir, new_pane)
            }
            Node::Stack { panes, expanded } if panes.contains(&target) => {
                *expanded = target;
                let old = std::mem::replace(self, Node::Leaf(target));
                *self = Node::Split {
                    id: split_id,
                    dir,
                    ratio: 0.5,
                    a: Box::new(old),
                    b: Box::new(Node::Leaf(new_pane)),
                    divider_hidden: false,
                };
                true
            }
            Node::Stack { .. } => false,
        }
    }

    pub fn viewport_column_owner(
        &self,
        target: PaneId,
        viewport_splits: &BTreeMap<SplitId, f32>,
    ) -> Option<ViewportColumn> {
        match self {
            Node::Split { id, a, b, .. } if viewport_splits.contains_key(id) => {
                if b.contains(target) {
                    Some(ViewportColumn::Split(*id))
                } else {
                    a.viewport_column_owner(target, viewport_splits)
                }
            }
            node => node.contains(target).then_some(ViewportColumn::Base),
        }
    }

    /// Remove a leaf, collapsing its parent split. Returns None when the
    /// whole node was the removed leaf.
    pub fn remove_leaf(self, target: PaneId) -> Option<Node> {
        match self {
            Node::Leaf(id) if id == target => None,
            leaf @ Node::Leaf(_) => Some(leaf),
            Node::Split { id, dir, ratio, a, b, divider_hidden } => {
                match (a.remove_leaf(target), b.remove_leaf(target)) {
                    (Some(a), Some(b)) => Some(Node::Split {
                        id,
                        dir,
                        ratio,
                        a: Box::new(a),
                        b: Box::new(b),
                        divider_hidden,
                    }),
                    (Some(a), None) => Some(a),
                    (None, Some(b)) => Some(b),
                    (None, None) => None,
                }
            }
            Node::Stack { panes, expanded } if !panes.contains(&target) => {
                Some(Node::Stack { panes, expanded })
            }
            Node::Stack { mut panes, expanded } => {
                panes.retain(|pane| *pane != target);
                match panes.as_slice() {
                    [] => None,
                    [pane] => Some(Node::Leaf(*pane)),
                    _ => {
                        let expanded = if expanded == target {
                            *panes.last().expect("retained stack is non-empty")
                        } else {
                            expanded
                        };
                        Some(Node::Stack { panes, expanded })
                    }
                }
            }
        }
    }

    pub fn deepest_split_for_pane(&self, target: PaneId, dir: SplitDir) -> Option<SplitId> {
        fn walk(node: &Node, target: PaneId, dir: SplitDir) -> (bool, Option<SplitId>) {
            match node {
                Node::Leaf(id) => (*id == target, None),
                Node::Split { id, dir: split_dir, a, b, .. } => {
                    let (a_contains, a_split) = walk(a, target, dir);
                    if a_split.is_some() {
                        return (true, a_split);
                    }
                    let (b_contains, b_split) = walk(b, target, dir);
                    if b_split.is_some() {
                        return (true, b_split);
                    }
                    let contains = a_contains || b_contains;
                    if contains && *split_dir == dir { (true, Some(*id)) } else { (contains, None) }
                }
                Node::Stack { panes, .. } => (panes.contains(&target), None),
            }
        }

        walk(self, target, dir).1
    }

    pub fn set_split_ratio(&mut self, target: SplitId, new_ratio: f32) -> bool {
        match self {
            Node::Leaf(_) => false,
            Node::Split { id, ratio, a, b, .. } => {
                if *id == target {
                    *ratio = new_ratio;
                    true
                } else {
                    a.set_split_ratio(target, new_ratio) || b.set_split_ratio(target, new_ratio)
                }
            }
            Node::Stack { .. } => false,
        }
    }

    /// Set whether split `target`'s divider is hidden. `Some(true)` when the
    /// value changed, `Some(false)` when it already had that value, `None`
    /// when `target` is not in this tree.
    pub fn set_divider_hidden(&mut self, target: SplitId, hidden: bool) -> Option<bool> {
        match self {
            Node::Leaf(_) | Node::Stack { .. } => None,
            Node::Split { id, divider_hidden, a, b, .. } => {
                if *id == target {
                    let changed = *divider_hidden != hidden;
                    *divider_hidden = hidden;
                    Some(changed)
                } else {
                    a.set_divider_hidden(target, hidden)
                        .or_else(|| b.set_divider_hidden(target, hidden))
                }
            }
        }
    }

    /// Whether split `target`'s divider is hidden, or `None` when `target`
    /// is not in this tree.
    pub fn divider_hidden(&self, target: SplitId) -> Option<bool> {
        match self {
            Node::Leaf(_) | Node::Stack { .. } => None,
            Node::Split { id, divider_hidden, a, b, .. } => {
                if *id == target {
                    Some(*divider_hidden)
                } else {
                    a.divider_hidden(target).or_else(|| b.divider_hidden(target))
                }
            }
        }
    }

    /// Append the id of every split in this tree whose divider is hidden.
    pub fn hidden_dividers(&self, out: &mut Vec<SplitId>) {
        if let Node::Split { id, a, b, divider_hidden, .. } = self {
            if *divider_hidden {
                out.push(*id);
            }
            a.hidden_dividers(out);
            b.hidden_dividers(out);
        }
    }

    pub fn split_ratio(&self, target: SplitId) -> Option<f32> {
        match self {
            Node::Leaf(_) | Node::Stack { .. } => None,
            Node::Split { id, ratio, a, b, .. } => {
                if *id == target {
                    Some(*ratio)
                } else {
                    a.split_ratio(target).or_else(|| b.split_ratio(target))
                }
            }
        }
    }
}
